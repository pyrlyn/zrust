//! Keeps the unwind info of the last function of each object the JIT runner loads (docs/ZJIT.md "JIT mode").
//!
//! LLVM 22's JITLink turns an object's `__compact_unwind` records into an `__unwind_info` table for libunwind. It
//! drops the records of the functions it prunes (unreferenced local ones), merges each record left into the one before
//! it when both have the same encoding and no LSDA, and then ends the table at the end of the function of the last
//! record left, not at the end of the last function: the functions whose records were merged into that last one fall
//! outside the table. libunwind finds no unwind info for them, and a panic through one of them stops with "failed to
//! initiate panic, error 5". LLVM fixed it after 23 was released (llvm-project 3700e7cebb, "[ORC] Fix malformed
//! Mach-O `__unwind_info` tables"). Until zrust's LLVM has the fix, the runner keeps the function laid out last alive
//! (`N_NO_DEAD_STRIP`), so that its record is the last one, and gives that record an encoding no other record has, so
//! that it is never merged away.

const std = @import("std");
const macho = std.macho;
const symbols = @import("codegen/macho_symbols.zig");

/// A bit of the arm64 compact unwind encoding that neither the frame nor the frameless mode uses, which libunwind
/// therefore ignores. Set, it makes the record's encoding unlike that of any record a compiler writes.
pub const unmergeable_bit: u32 = 0x20;

const record_size = 32;
const function_field = 0;
const encoding_field = 12;
const lsda_field = 24;
const mode_mask: u32 = 0x0f000000;
/// The modes whose records JITLink merges and in which `unmergeable_bit` means nothing. A DWARF record is never
/// merged, and one without unwind info has none to lose.
const mode_frameless: u32 = 0x02000000;
const mode_frame: u32 = 0x04000000;

const Section = struct { offset: usize, size: usize, reloff: usize, nreloc: usize };

/// Where the function a record names will lie once JITLink has laid the object out: by section, then by address.
const Place = struct {
    section: u32,
    address: u64,

    fn after(a: Place, b: Place) bool {
        return a.section > b.section or (a.section == b.section and a.address > b.address);
    }
};

fn read(comptime T: type, bytes: []const u8, offset: usize) error{Malformed}!T {
    if (offset > bytes.len or @sizeOf(T) > bytes.len - offset) return error.Malformed;
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

/// The `__LD,__compact_unwind` section of an object, if it has one.
fn compactUnwind(commands: []const u8) error{Malformed}!?Section {
    var offset: usize = 0;
    while (offset < commands.len) {
        const length: usize = try read(u32, commands, offset + 4);
        if (try read(u32, commands, offset) == @intFromEnum(macho.LC.SEGMENT_64)) {
            const count: usize = try read(u32, commands, offset + @offsetOf(macho.segment_command_64, "nsects"));
            for (0..count) |i| {
                const s = offset + @sizeOf(macho.segment_command_64) + i * @sizeOf(macho.section_64);
                if (s + @sizeOf(macho.section_64) > offset + length) return error.Malformed;
                const section = std.mem.bytesToValue(macho.section_64, commands[s..][0..@sizeOf(macho.section_64)]);
                if (!std.mem.eql(u8, section.segName(), "__LD") or !std.mem.eql(u8, section.sectName(), "__compact_unwind")) continue;
                return .{ .offset = section.offset, .size = std.math.cast(usize, section.size) orelse return error.Malformed, .reloff = section.reloff, .nreloc = section.nreloc };
            }
        }
        offset += length;
    }
    return null;
}

/// What to change in an object: the file offsets of the `n_desc` of the symbol of the function laid out last, to give
/// `N_NO_DEAD_STRIP`, and of the encoding of its record, to give `unmergeable_bit`.
pub const Tail = struct { desc: ?usize, encoding: ?usize };

const n_desc = @offsetOf(macho.nlist_64, "n_desc");
const n_value = @offsetOf(macho.nlist_64, "n_value");

/// The symbol defined at an address of a section, as JITLink names the function a section relocation points at.
fn symbolAt(table: symbols.SymbolTable, section: u8, address: u64) error{Malformed}!?usize {
    for (0..table.nsyms) |i| {
        const symbol = i * symbols.symbol_size;
        const n_type = table.symbols[symbol + @offsetOf(macho.nlist_64, "n_type")];
        if (n_type & macho.N_STAB != 0 or n_type & macho.N_TYPE != macho.N_SECT) continue;
        if (table.symbols[symbol + @offsetOf(macho.nlist_64, "n_sect")] != section) continue;
        if (try read(u64, table.symbols, symbol + n_value) == address) return i;
    }
    return null;
}

/// What keeps the unwind info of an object's last function. Null when nothing needs to change, or the object is not
/// a 64-bit arm64 Mach-O one.
pub fn tail(bytes: []const u8) error{Malformed}!?Tail {
    const table = try symbols.parse(bytes) orelse return null;
    const cu = try compactUnwind(table.commands) orelse return null;
    if (cu.size % record_size != 0 or cu.offset > bytes.len or cu.size > bytes.len - cu.offset) return error.Malformed;
    const relocation_size = @sizeOf(macho.relocation_info);
    const relocations_size = std.math.mul(usize, cu.nreloc, relocation_size) catch return error.Malformed;
    if (cu.reloff > bytes.len or relocations_size > bytes.len - cu.reloff) return error.Malformed;

    // A record names its function by a relocation of its first field: against a symbol, plus the field's value, or
    // against a section, at the address the field holds.
    const Last = struct { record: usize, place: Place, symbol: ?usize };
    var last: ?Last = null;
    for (0..cu.nreloc) |i| {
        const r = try read(u32, bytes, cu.reloff + i * relocation_size);
        const info = try read(u32, bytes, cu.reloff + i * relocation_size + 4);
        if (r >= cu.size or r % record_size != function_field) continue;
        const index: usize = info & 0xffffff;
        const external = info >> 27 & 1 == 1;
        const value = try read(u64, bytes, cu.offset + r);
        var record: Last = .{ .record = r / record_size, .place = .{ .section = @intCast(index), .address = value }, .symbol = null };
        if (external) {
            if (index >= table.nsyms) return error.Malformed;
            const symbol = index * symbols.symbol_size;
            const section = table.symbols[symbol + @offsetOf(macho.nlist_64, "n_sect")];
            // A record of a function defined elsewhere, which JITLink refuses anyway.
            if (section == 0) continue;
            record.place = .{ .section = section, .address = (try read(u64, table.symbols, symbol + n_value)) +% value };
            if (value == 0) record.symbol = index;
        }
        if (last == null or record.place.after(last.?.place)) last = record;
    }
    var found = last orelse return null;
    if (found.symbol == null and found.place.section <= std.math.maxInt(u8)) {
        found.symbol = try symbolAt(table, @intCast(found.place.section), found.place.address);
    }
    var result: Tail = .{ .desc = null, .encoding = null };
    if (found.symbol) |symbol| {
        const desc = table.symoff + symbol * symbols.symbol_size + n_desc;
        if (try read(u16, bytes, desc) & macho.N_NO_DEAD_STRIP == 0) result.desc = desc;
    }
    const lsda = for (0..cu.nreloc) |i| {
        if (try read(u32, bytes, cu.reloff + i * relocation_size) == found.record * record_size + lsda_field) break true;
    } else false;
    const encoding = cu.offset + found.record * record_size + encoding_field;
    const mode = try read(u32, bytes, encoding) & mode_mask;
    if (!lsda and (mode == mode_frame or mode == mode_frameless)) result.encoding = encoding;
    return if (result.desc == null and result.encoding == null) null else result;
}

// ---- Tests ------------------------------------------------------------------------------------------------------

const Builder = struct {
    bytes: [1024]u8 = @splat(0),
    fn put32(b: *Builder, offset: usize, v: u32) void {
        std.mem.writeInt(u32, b.bytes[offset..][0..4], v, .little);
    }
    fn put16(b: *Builder, offset: usize, v: u16) void {
        std.mem.writeInt(u16, b.bytes[offset..][0..2], v, .little);
    }
    fn put64(b: *Builder, offset: usize, v: u64) void {
        std.mem.writeInt(u64, b.bytes[offset..][0..8], v, .little);
    }
};

const Record = struct { address: u64, encoding: u32, lsda: bool = false, symbol: ?u32 = null };

/// An arm64 object with `__text` (section 1, three functions at 0, 0x10 and 0x20, the symbols `_a`, `_b`, `_c`)
/// and `__compact_unwind` (section 2) holding the records given, each naming its function through a section
/// relocation, or through a symbol one.
const sym_off = 0x2c0 + 8 * 8;

fn testObject(records: []const Record) Builder {
    var b: Builder = .{};
    const segment = @sizeOf(macho.mach_header_64);
    const segment_size = @sizeOf(macho.segment_command_64) + 2 * @sizeOf(macho.section_64);
    const symtab = segment + segment_size;
    const commands_size = segment_size + @sizeOf(macho.symtab_command);
    const text_off = 0x200;
    const cu_off = 0x240;
    const rel_off = cu_off + 4 * record_size;
    comptime std.debug.assert(sym_off == rel_off + 8 * 8);
    const str_off = sym_off + 3 * @sizeOf(macho.nlist_64);
    b.put32(0, macho.MH_MAGIC_64);
    b.put32(4, macho.CPU_TYPE_ARM64);
    b.put32(12, macho.MH_OBJECT);
    b.put32(16, 2);
    b.put32(20, commands_size);
    b.put32(segment, @intFromEnum(macho.LC.SEGMENT_64));
    b.put32(segment + 4, segment_size);
    b.put32(segment + @offsetOf(macho.segment_command_64, "nsects"), 2);
    const text = segment + @sizeOf(macho.segment_command_64);
    @memcpy(b.bytes[text..][0..6], "__text");
    @memcpy(b.bytes[text + 16 ..][0..6], "__TEXT");
    b.put64(text + 40, 0x30);
    b.put32(text + 48, text_off);
    const cu = text + @sizeOf(macho.section_64);
    @memcpy(b.bytes[cu..][0..16], "__compact_unwind");
    @memcpy(b.bytes[cu + 16 ..][0..4], "__LD");
    b.put64(cu + 32, 0x30);
    b.put64(cu + 40, records.len * record_size);
    b.put32(cu + 48, cu_off);
    b.put32(cu + 56, rel_off);
    var nreloc: u32 = 0;
    for (records, 0..) |rec, i| {
        const at = cu_off + i * record_size;
        b.put32(at + encoding_field, rec.encoding);
        b.put64(at + function_field, if (rec.symbol == null) rec.address else 0);
        // ARM64_RELOC_UNSIGNED, 8 bytes: against section 1, or the symbol.
        const info: u32 = (3 << 25) | if (rec.symbol) |s| s | (1 << 27) else 1;
        b.put32(rel_off + nreloc * 8, @intCast(i * record_size));
        b.put32(rel_off + nreloc * 8 + 4, info);
        nreloc += 1;
        if (rec.lsda) {
            b.put32(rel_off + nreloc * 8, @intCast(i * record_size + lsda_field));
            b.put32(rel_off + nreloc * 8 + 4, (3 << 25) | 1);
            nreloc += 1;
        }
    }
    b.put32(cu + 60, nreloc);
    b.put32(symtab, @intFromEnum(macho.LC.SYMTAB));
    b.put32(symtab + 4, @sizeOf(macho.symtab_command));
    b.put32(symtab + 8, sym_off);
    b.put32(symtab + 12, 3);
    b.put32(symtab + 16, str_off);
    b.put32(symtab + 20, 10);
    for (0..3) |i| {
        const s = sym_off + i * @sizeOf(macho.nlist_64);
        b.put32(s, @intCast(1 + i * 3));
        b.bytes[s + 4] = macho.N_SECT;
        b.bytes[s + 5] = 1;
        b.put64(s + 8, i * 0x10);
    }
    @memcpy(b.bytes[str_off..][0..10], "\x00_a\x00_b\x00_c\x00");
    return b;
}

test "the record of the function laid out last is the one to keep, wherever it is in the section" {
    var b = testObject(&.{
        .{ .address = 0x20, .encoding = mode_frame },
        .{ .address = 0x00, .encoding = mode_frame },
        .{ .address = 0x10, .encoding = mode_frame },
    });
    try std.testing.expectEqual(Tail{ .desc = sym_off + 2 * 16 + n_desc, .encoding = 0x240 + encoding_field }, (try tail(&b.bytes)).?);
    b = testObject(&.{
        .{ .address = 0x00, .encoding = mode_frameless | 0x1000 },
        .{ .address = 0, .encoding = mode_frameless | 0x1000, .symbol = 2 },
    });
    try std.testing.expectEqual(Tail{ .desc = sym_off + 2 * 16 + n_desc, .encoding = 0x240 + record_size + encoding_field }, (try tail(&b.bytes)).?);
}

test "a record JITLink never merges keeps its encoding, its function is still kept alive" {
    var b = testObject(&.{
        .{ .address = 0x00, .encoding = mode_frame },
        .{ .address = 0x10, .encoding = mode_frame, .lsda = true },
    });
    try std.testing.expectEqual(Tail{ .desc = sym_off + 16 + n_desc, .encoding = null }, (try tail(&b.bytes)).?);
    b = testObject(&.{
        .{ .address = 0x00, .encoding = mode_frame },
        .{ .address = 0x10, .encoding = 0x03000000 },
    });
    try std.testing.expectEqual(Tail{ .desc = sym_off + 16 + n_desc, .encoding = null }, (try tail(&b.bytes)).?);
    // Kept alive already, and never merged: nothing to change.
    b.put16(sym_off + 16 + n_desc, macho.N_NO_DEAD_STRIP);
    try std.testing.expectEqual(@as(?Tail, null), try tail(&b.bytes));
}

test "other objects are not touched, and a malformed one is told apart" {
    try std.testing.expectEqual(@as(?Tail, null), try tail("\x7fELF and more"));
    var b = testObject(&.{.{ .address = 0x00, .encoding = mode_frame }});
    // The relocations of `__compact_unwind` far past the end of the object.
    const cu_reloff = @sizeOf(macho.mach_header_64) + @sizeOf(macho.segment_command_64) + @sizeOf(macho.section_64) + 56;
    b.put32(cu_reloff, 0x7fffffff);
    try std.testing.expectError(error.Malformed, tail(&b.bytes));
}
