//! Unwind info of the image the native runner links (docs/ZJIT.md "JIT mode").
//!
//! The objects carry `__LD,__compact_unwind` (one record per function: zjit writes only these) and `__eh_frame`
//! (LLVM's DWARF CFI). A linked image holds instead one `__TEXT,__unwind_info` table, which a static linker builds
//! from the records, and which libunwind finds through dyld. The runner builds the same table for its whole image,
//! one table across every object, and hands it, with the image's `__eh_frame`, to libunwind through
//! `__unw_add_find_dynamic_unwind_sections`.

const std = @import("std");
const macho = std.macho;

pub const Error = error{ OutOfMemory, TooFar, TooManyPersonalities, BadEhFrame };

/// One function's unwind info, at its run address.
pub const Entry = struct {
    start: u64,
    length: u32,
    encoding: u32,
    /// The address of a pointer to the personality routine (`__unwind_info` names it indirectly).
    personality_slot: u64 = 0,
    lsda: u64 = 0,
};

/// The most entries of a second-level page, as ld64 fills a 4 KiB page.
const page_entries = 511;
/// The mode of an arm64 encoding whose low 24 bits are the offset of the function's FDE in `__eh_frame`.
pub const dwarf_mode: u32 = @as(u32, @backingInt(macho.UNWIND_ARM64_MODE.DWARF)) << 24;
pub const dwarf_offset_mask: u32 = 0x00ff_ffff;

/// Builds `__unwind_info` for `entries` (sorted here), whose offsets are taken from `base`. A function a record
/// does not cover gets encoding 0 (no unwind info) instead of its neighbour's.
pub fn build(gpa: std.mem.Allocator, base: u64, entries: []Entry) Error![]u8 {
    const sorted = for (1..entries.len) |i| {
        if (entries[i].start < entries[i - 1].start) break false;
    } else true;
    if (!sorted) {
        std.sort.pdq(Entry, entries, {}, struct {
            fn lessThan(_: void, a: Entry, b: Entry) bool {
                return a.start < b.start;
            }
        }.lessThan);
    }

    var personalities: [3]u64 = undefined;
    var personality_count: usize = 0;
    const Row = struct { offset: u32, encoding: u32, lsda: u32 };
    var rows: std.ArrayList(Row) = try .initCapacity(gpa, entries.len + 1);
    defer rows.deinit(gpa);
    var lsda_count: usize = 0;
    var end: u64 = base;
    for (entries) |entry| {
        if (entry.start < end) continue; // a second record of one function, or an overlap: the first stands
        if (entry.start > end and rows.items.len > 0) try rows.append(gpa, .{ .offset = try offsetOf(base, end), .encoding = 0, .lsda = 0 });
        var encoding = entry.encoding & ~(macho.UNWIND_PERSONALITY_MASK | macho.UNWIND_HAS_LSDA);
        if (entry.personality_slot != 0) {
            const index = for (personalities[0..personality_count], 0..) |p, i| {
                if (p == entry.personality_slot) break i;
            } else add: {
                if (personality_count == personalities.len) return error.TooManyPersonalities;
                personalities[personality_count] = entry.personality_slot;
                personality_count += 1;
                break :add personality_count - 1;
            };
            encoding |= @as(u32, @intCast(index + 1)) << 28;
        }
        var lsda: u32 = 0;
        if (entry.lsda != 0) {
            encoding |= macho.UNWIND_HAS_LSDA;
            lsda = try offsetOf(base, entry.lsda);
            lsda_count += 1;
        }
        try rows.append(gpa, .{ .offset = try offsetOf(base, entry.start), .encoding = encoding, .lsda = lsda });
        end = entry.start + @max(entry.length, 1);
    }

    const pages = std.math.divCeil(usize, rows.items.len, page_entries) catch unreachable;
    const header_len = @sizeOf(macho.unwind_info_section_header);
    const personalities_at = header_len;
    const index_at = personalities_at + 4 * personality_count;
    const lsda_at = index_at + @sizeOf(macho.unwind_info_section_header_index_entry) * (pages + 1);
    const pages_at = lsda_at + @sizeOf(macho.unwind_info_section_header_lsda_index_entry) * lsda_count;
    const page_header_len = @sizeOf(macho.unwind_info_regular_second_level_page_header);
    const total = pages_at + pages * page_header_len + rows.items.len * @sizeOf(macho.unwind_info_regular_second_level_entry);
    const out = try gpa.alloc(u8, total);
    errdefer gpa.free(out);

    put(out, 0, macho.unwind_info_section_header{
        .commonEncodingsArraySectionOffset = header_len,
        .commonEncodingsArrayCount = 0,
        .personalityArraySectionOffset = personalities_at,
        .personalityArrayCount = @intCast(personality_count),
        .indexSectionOffset = @intCast(index_at),
        .indexCount = @intCast(pages + 1),
    });
    for (personalities[0..personality_count], 0..) |slot, i| put(out, personalities_at + 4 * i, try offsetOf(base, slot));
    var lsda_next = lsda_at;
    var page_at = pages_at;
    for (0..pages) |p| {
        const page_rows = rows.items[p * page_entries .. @min(rows.items.len, (p + 1) * page_entries)];
        put(out, index_at + p * @sizeOf(macho.unwind_info_section_header_index_entry), macho.unwind_info_section_header_index_entry{
            .functionOffset = page_rows[0].offset,
            .secondLevelPagesSectionOffset = @intCast(page_at),
            .lsdaIndexArraySectionOffset = @intCast(lsda_next),
        });
        put(out, page_at, macho.unwind_info_regular_second_level_page_header{
            .entryPageOffset = page_header_len,
            .entryCount = @intCast(page_rows.len),
        });
        page_at += page_header_len;
        for (page_rows) |row| {
            put(out, page_at, macho.unwind_info_regular_second_level_entry{ .functionOffset = row.offset, .encoding = row.encoding });
            page_at += @sizeOf(macho.unwind_info_regular_second_level_entry);
            if (row.encoding & macho.UNWIND_HAS_LSDA != 0) {
                put(out, lsda_next, macho.unwind_info_section_header_lsda_index_entry{ .functionOffset = row.offset, .lsdaOffset = row.lsda });
                lsda_next += @sizeOf(macho.unwind_info_section_header_lsda_index_entry);
            }
        }
    }
    // The last index entry ends the table: a pc past it has no unwind info.
    put(out, index_at + pages * @sizeOf(macho.unwind_info_section_header_index_entry), macho.unwind_info_section_header_index_entry{
        .functionOffset = try offsetOf(base, end),
        .secondLevelPagesSectionOffset = 0,
        .lsdaIndexArraySectionOffset = @intCast(lsda_next),
    });
    return out;
}

fn offsetOf(base: u64, address: u64) Error!u32 {
    if (address < base) return error.TooFar;
    return std.math.cast(u32, address - base) orelse error.TooFar;
}

fn put(out: []u8, at: usize, value: anytype) void {
    const bytes = std.mem.asBytes(&value);
    @memcpy(out[at..][0..bytes.len], bytes);
}

// ---- __eh_frame --------------------------------------------------------------------------------------------------

/// An FDE of the image's `__eh_frame`: the function it starts at, and its offset in the section.
pub const Fde = struct { pc: u64, length: u64, offset: u32 };

/// The FDEs of a relocated `__eh_frame` at `address`, with the functions they describe.
pub fn fdes(gpa: std.mem.Allocator, bytes: []const u8, address: u64) Error![]Fde {
    var out: std.ArrayList(Fde) = .empty;
    errdefer out.deinit(gpa);
    // CIE offset -> its FDE pointer encoding.
    var encodings: std.AutoHashMapUnmanaged(usize, u8) = .empty;
    defer encodings.deinit(gpa);
    var at: usize = 0;
    while (at + 4 <= bytes.len) {
        const length = std.mem.readInt(u32, bytes[at..][0..4], .little);
        if (length == 0) break;
        if (length == 0xffff_ffff) return error.BadEhFrame; // 64-bit DWARF: not written for Mach-O
        const body_at = at + 4;
        if (length > bytes.len - body_at or length < 4) return error.BadEhFrame;
        const body = bytes[body_at..][0..length];
        const id = std.mem.readInt(u32, body[0..4], .little);
        if (id == 0) {
            try encodings.put(gpa, at, try cieFdeEncoding(body[4..]));
        } else {
            if (id > body_at) return error.BadEhFrame;
            const cie = body_at - id;
            const encoding = encodings.get(cie) orelse return error.BadEhFrame;
            const record = bytes[0 .. body_at + length];
            const field = body_at + 4;
            const pc = try readPointer(record, field, address + field, encoding);
            // The range: the same size, never relative.
            const range = try readPointer(record, field + try pointerSize(encoding), 0, encoding & 0x0f);
            try out.append(gpa, .{ .pc = pc, .length = range, .offset = std.math.cast(u32, at) orelse return error.BadEhFrame });
        }
        at = body_at + length;
    }
    return out.toOwnedSlice(gpa);
}

/// The `R` augmentation of a CIE (after its id): how its FDEs encode their addresses.
fn cieFdeEncoding(body: []const u8) Error!u8 {
    var r = Reader{ .bytes = body };
    const version = try r.byte();
    const augmentation = try r.string();
    _ = try r.uleb();
    _ = try r.sleb();
    if (version == 1) _ = try r.byte() else _ = try r.uleb();
    if (augmentation.len == 0 or augmentation[0] != 'z') return 0;
    _ = try r.uleb();
    for (augmentation[1..]) |a| switch (a) {
        'R' => return try r.byte(),
        'L' => _ = try r.byte(),
        'P' => {
            const encoding = try r.byte();
            const size = try pointerSize(encoding);
            if (size > r.bytes.len - r.at) return error.BadEhFrame;
            r.at += size;
        },
        'S', 'B' => {},
        else => return error.BadEhFrame,
    };
    return 0;
}

fn pointerSize(encoding: u8) Error!usize {
    return switch (encoding & 0x0f) {
        0x00, 0x04, 0x0c => 8,
        0x03, 0x0b => 4,
        0x02, 0x0a => 2,
        else => error.BadEhFrame,
    };
}

fn readPointer(bytes: []const u8, at: usize, address: u64, encoding: u8) Error!u64 {
    const size = try pointerSize(encoding);
    if (at + size > bytes.len) return error.BadEhFrame;
    const raw: i64 = switch (encoding & 0x0f) {
        0x00, 0x04 => @bitCast(std.mem.readInt(u64, bytes[at..][0..8], .little)),
        0x0c => std.mem.readInt(i64, bytes[at..][0..8], .little),
        0x03 => std.mem.readInt(u32, bytes[at..][0..4], .little),
        0x0b => std.mem.readInt(i32, bytes[at..][0..4], .little),
        0x02 => std.mem.readInt(u16, bytes[at..][0..2], .little),
        0x0a => std.mem.readInt(i16, bytes[at..][0..2], .little),
        else => unreachable,
    };
    return switch (encoding & 0x70) {
        0x00 => @bitCast(raw),
        0x10 => address +% @as(u64, @bitCast(raw)),
        else => error.BadEhFrame,
    };
}

const Reader = struct {
    bytes: []const u8,
    at: usize = 0,
    fn byte(r: *Reader) Error!u8 {
        if (r.at >= r.bytes.len) return error.BadEhFrame;
        r.at += 1;
        return r.bytes[r.at - 1];
    }
    fn string(r: *Reader) Error![]const u8 {
        const rest = r.bytes[@min(r.at, r.bytes.len)..];
        const n = std.mem.indexOfScalar(u8, rest, 0) orelse return error.BadEhFrame;
        r.at += n + 1;
        return rest[0..n];
    }
    fn uleb(r: *Reader) Error!u64 {
        var value: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            if (shift < 64) value |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) return value;
            shift += 7;
            if (shift > 70) return error.BadEhFrame;
        }
    }
    fn sleb(r: *Reader) Error!i64 {
        var value: i64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try r.byte();
            if (shift < 64) value |= @as(i64, b & 0x7f) << @intCast(shift);
            shift += 7;
            if (b & 0x80 == 0) {
                if (shift < 64 and b & 0x40 != 0) value |= @as(i64, -1) << @intCast(shift);
                return value;
            }
            if (shift > 70) return error.BadEhFrame;
        }
    }
};

// ---- Registration with libunwind ---------------------------------------------------------------------------------

/// libunwind's view of an image's unwind sections (`libunwind.h`).
const DynamicSections = extern struct {
    dso_base: usize,
    dwarf_section: usize,
    dwarf_section_length: usize,
    compact_unwind_section: usize,
    compact_unwind_section_length: usize,
};

extern "c" fn __unw_add_find_dynamic_unwind_sections(find: *const fn (usize, *DynamicSections) callconv(.c) c_int) c_int;

/// Code with an unwind table of its own, whose offsets are taken from `base`.
pub const Range = struct { code: []const u8, base: u64, unwind_info: []const u8, eh_frame: []const u8 = &.{} };

/// The image's code, one image per process. Read by libunwind on any thread, so set before the program starts.
var registered: []const Range = &.{};
/// libunwind refuses to add the same finder twice; it reads whatever is registered last.
var added = false;

/// Tells libunwind where the unwind info of the image is: a table for each range, and the range's `__eh_frame` (empty
/// if none). `ranges` is copied; it stays registered until the next call.
pub fn register(ranges: []const Range) !void {
    registered = try std.heap.smp_allocator.dupe(Range, ranges);
    if (!added and __unw_add_find_dynamic_unwind_sections(find) != 0) return error.UnwindRegistration;
    added = true;
}

fn find(address: usize, info: *DynamicSections) callconv(.c) c_int {
    for (registered) |range| {
        if (address < @intFromPtr(range.code.ptr) or address >= @intFromPtr(range.code.ptr) + range.code.len) continue;
        info.* = .{
            .dso_base = @intCast(range.base),
            .dwarf_section = @intFromPtr(range.eh_frame.ptr),
            .dwarf_section_length = range.eh_frame.len,
            .compact_unwind_section = @intFromPtr(range.unwind_info.ptr),
            .compact_unwind_section_length = range.unwind_info.len,
        };
        return 1;
    }
    return 0;
}

// ---- Tests ----------------------------------------------------------------------------------------------------------

/// libunwind's lookup (`UnwindCursor::getInfoFromCompactEncodingSection`), regular pages only: the encoding and LSDA
/// offset of the function `offset` falls in, or null for none.
fn lookup(table: []const u8, offset: u32) ?struct { encoding: u32, lsda: u32, personality: u32 } {
    const header = std.mem.bytesToValue(macho.unwind_info_section_header, table[0..@sizeOf(macho.unwind_info_section_header)]);
    const Index = macho.unwind_info_section_header_index_entry;
    const index = std.mem.bytesAsSlice(Index, table[header.indexSectionOffset..][0 .. header.indexCount * @sizeOf(Index)]);
    var low: usize = 0;
    var high: usize = index.len;
    const last = index.len - 1;
    while (low < high) {
        const mid = (low + high) / 2;
        if (index[mid].functionOffset <= offset) {
            if (mid == last or index[mid + 1].functionOffset > offset) {
                low = mid;
                break;
            }
            low = mid + 1;
        } else high = mid;
    }
    if (low == last) return null;
    const page_at = index[low].secondLevelPagesSectionOffset;
    const page = std.mem.bytesToValue(macho.unwind_info_regular_second_level_page_header, table[page_at..][0..8]);
    std.debug.assert(page.kind == .REGULAR);
    const Row = macho.unwind_info_regular_second_level_entry;
    const rows = std.mem.bytesAsSlice(Row, table[page_at + page.entryPageOffset ..][0 .. page.entryCount * @sizeOf(Row)]);
    var found: ?usize = null;
    for (rows, 0..) |row, i| {
        if (row.functionOffset <= offset) found = i;
    }
    const row = rows[found orelse return null];
    if (row.encoding == 0) return null;
    var lsda: u32 = 0;
    if (row.encoding & macho.UNWIND_HAS_LSDA != 0) {
        const Lsda = macho.unwind_info_section_header_lsda_index_entry;
        const from = index[low].lsdaIndexArraySectionOffset;
        const to = index[low + 1].lsdaIndexArraySectionOffset;
        for (std.mem.bytesAsSlice(Lsda, table[from..to])) |entry| {
            if (entry.functionOffset == row.functionOffset) lsda = entry.lsdaOffset;
        }
    }
    var personality: u32 = 0;
    const p = (row.encoding & macho.UNWIND_PERSONALITY_MASK) >> 28;
    if (p != 0) personality = std.mem.readInt(u32, table[header.personalityArraySectionOffset + 4 * (p - 1) ..][0..4], .little);
    return .{ .encoding = row.encoding, .lsda = lsda, .personality = personality };
}

test "unwind info: every function its own record, gaps and the end without unwind info, LSDAs and personalities" {
    const t = std.testing;
    const base: u64 = 0x1_0000_0000;
    const frame: u32 = 0x0400_0000;
    var entries: std.ArrayList(Entry) = .empty;
    defer entries.deinit(t.allocator);
    // 1500 functions of 16 bytes, three pages; every third has an LSDA, with gaps after every seventh. Built out of
    // order.
    var i: u32 = 1500;
    while (i > 0) {
        i -= 1;
        try entries.append(t.allocator, .{
            .start = base + 32 * @as(u64, i),
            .length = if (i % 7 == 0) 8 else 32,
            .encoding = frame | i,
            .personality_slot = if (i % 3 == 0) base + 0x10_0000 else 0,
            .lsda = if (i % 3 == 0) base + 0x20_0000 + i else 0,
        });
    }
    const table = try build(t.allocator, base, entries.items);
    defer t.allocator.free(table);
    for (0..1500) |n| {
        const f: u32 = @intCast(n);
        const hit = lookup(table, 32 * f + 4).?;
        try t.expectEqual(frame | f, hit.encoding & ~(macho.UNWIND_PERSONALITY_MASK | macho.UNWIND_HAS_LSDA));
        if (f % 3 == 0) {
            try t.expectEqual(@as(u32, 0x20_0000) + f, hit.lsda);
            try t.expectEqual(@as(u32, 0x10_0000), hit.personality);
        } else try t.expectEqual(@as(u32, 0), hit.encoding & macho.UNWIND_HAS_LSDA);
        // Past the end of a short function: none, not the function's.
        if (f % 7 == 0) try t.expectEqual(null, lookup(table, 32 * f + 12));
    }
    try t.expectEqual(null, lookup(table, 32 * 1500));
}

test "unwind info: at most three personalities, offsets within 4 GiB of the base" {
    const t = std.testing;
    var entries = [_]Entry{
        .{ .start = 0x1000, .length = 4, .encoding = 0, .personality_slot = 0x10 },
        .{ .start = 0x1004, .length = 4, .encoding = 0, .personality_slot = 0x20 },
        .{ .start = 0x1008, .length = 4, .encoding = 0, .personality_slot = 0x30 },
        .{ .start = 0x100c, .length = 4, .encoding = 0, .personality_slot = 0x40 },
    };
    try t.expectError(error.TooManyPersonalities, build(t.allocator, 0, &entries));
    var far = [_]Entry{.{ .start = 0x2_0000_0000, .length = 4, .encoding = 0 }};
    try t.expectError(error.TooFar, build(t.allocator, 0, &far));
}

test "eh_frame: the FDEs and the functions they start at" {
    const t = std.testing;
    // A CIE "zR" with pcrel|sdata4 FDE pointers, then two FDEs.
    const cie = [_]u8{ 0x10, 0, 0, 0, 0, 0, 0, 0, 1, 'z', 'R', 0, 1, 0x78, 0x1e, 1, 0x1b, 0x0c, 0x1f, 0, 0, 0, 0 };
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(t.allocator);
    try bytes.appendSlice(t.allocator, cie[0..20]);
    for ([_]i32{ -0x100, 0x40 }) |delta| {
        const at = bytes.items.len;
        try bytes.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, 12)));
        try bytes.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, @intCast(at + 4))));
        try bytes.appendSlice(t.allocator, &std.mem.toBytes(delta));
        try bytes.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, 16)));
    }
    try bytes.appendSlice(t.allocator, &.{ 0, 0, 0, 0 });
    const found = try fdes(t.allocator, bytes.items, 0x5000);
    defer t.allocator.free(found);
    try t.expectEqual(@as(usize, 2), found.len);
    try t.expectEqual(Fde{ .pc = 0x5000 + 20 + 8 - 0x100, .length = 16, .offset = 20 }, found[0]);
    try t.expectEqual(Fde{ .pc = 0x5000 + 36 + 8 + 0x40, .length = 16, .offset = 36 }, found[1]);
}

test "eh_frame: rejects an FDE truncated before its pc and range, and a truncated CIE P augmentation" {
    const t = std.testing;
    // A valid CIE "zR" with sdata4 pointers, followed by a truncated FDE (length = 4, only the CIE pointer)
    // and trailing bytes from a following record.
    const cie = [_]u8{ 0x10, 0, 0, 0, 0, 0, 0, 0, 1, 'z', 'R', 0, 1, 0x78, 0x1e, 1, 0x1b, 0x0c, 0x1f, 0 };
    var truncated_fde: std.ArrayList(u8) = .empty;
    defer truncated_fde.deinit(t.allocator);
    try truncated_fde.appendSlice(t.allocator, &cie);
    const fde_at = truncated_fde.items.len;
    try truncated_fde.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, 4))); // length = 4 (no pc/range)
    try truncated_fde.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, @intCast(fde_at + 4)))); // cie id
    // Trailing bytes that would be read if fdes() ignored the FDE's own length.
    try truncated_fde.appendSlice(t.allocator, &.{ 0, 0, 0, 0, 16, 0, 0, 0 });
    try t.expectError(error.BadEhFrame, fdes(t.allocator, truncated_fde.items, 0x5000));

    // A CIE with "zP" whose personality pointer encoding (u64) runs past the end of the CIE body.
    const bad_cie = [_]u8{
        0x0d, 0, 0, 0, // length = 13
        0, 0, 0, 0, // id = 0 (CIE)
        1, // version
        'z', 'P', 0, // augmentation
        1, // code alignment
        0x78, // data alignment
        0x1e, // return register
        2, // aug data len
        0x04, // encoding = udata8 (8 bytes needed, only 0 remain)
    };
    try t.expectError(error.BadEhFrame, fdes(t.allocator, &bad_cie, 0x5000));
}

test "unwind info: sorted and unsorted inputs produce identical tables" {
    const t = std.testing;
    var sorted = [_]Entry{
        .{ .start = 0x1000, .length = 16, .encoding = 0x0200_0000 },
        .{ .start = 0x1020, .length = 24, .encoding = 0x0200_0001, .personality_slot = 0x1080, .lsda = 0x1100 },
        .{ .start = 0x1040, .length = 12, .encoding = 0x0200_0002 },
    };
    var unsorted = [_]Entry{ sorted[2], sorted[0], sorted[1] };
    const a = try build(t.allocator, 0x1000, &sorted);
    defer t.allocator.free(a);
    const b = try build(t.allocator, 0x1000, &unsorted);
    defer t.allocator.free(b);
    try t.expectEqualSlices(u8, a, b);
}
