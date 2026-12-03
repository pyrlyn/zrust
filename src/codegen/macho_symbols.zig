//! Checked symbol-table access for thin little-endian ARM64 Mach-O relocatable objects.
//! Narrow metadata operations only; this is not a general linker/object validator.
const std = @import("std");
const macho = std.macho;

pub const header_size = @sizeOf(macho.mach_header_64);
pub const command_size = @sizeOf(macho.load_command);
pub const symtab_size = @sizeOf(macho.symtab_command);
pub const symbol_size = @sizeOf(macho.nlist_64);

const Table = struct { symoff: usize, nsyms: usize, stroff: usize, strsize: usize };

pub fn word(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn range(bytes: []const u8, start: usize, size: usize) error{Malformed}![]const u8 {
    if (start > bytes.len or size > bytes.len - start) return error.Malformed;
    return bytes[start..][0..size];
}

pub const SymbolTable = struct {
    commands: []const u8,
    symbols: []const u8,
    strings: []const u8,
    symoff: usize,
    nsyms: usize,

    pub fn name(t: SymbolTable, i: usize) error{Malformed}![]const u8 {
        if (i >= t.nsyms) return error.Malformed;
        const index: usize = word(t.symbols, i * symbol_size);
        if (index >= t.strings.len) return error.Malformed;
        // The final NUL was checked when parsing the table, so every suffix terminates.
        return t.strings[index..std.mem.indexOfScalarPos(u8, t.strings, index, 0).?];
    }

    /// Retention needs real defined sections, not just a symbol name. Validate the segment
    /// command lengths and count their section ordinals (1-based in nlist_64).
    fn sectionCount(t: SymbolTable) error{Malformed}!usize {
        var n: usize = 0;
        var offset: usize = 0;
        while (offset < t.commands.len) {
            const cmd = t.commands[offset..];
            const length: usize = word(cmd, 4);
            if (word(cmd, 0) == @intFromEnum(macho.LC.SEGMENT_64)) {
                const segment_size = @sizeOf(macho.segment_command_64);
                if (length < segment_size) return error.Malformed;
                const count: usize = word(cmd, @offsetOf(macho.segment_command_64, "nsects"));
                const section_bytes = std.math.mul(usize, count, @sizeOf(macho.section_64)) catch return error.Malformed;
                if (section_bytes != length - segment_size) return error.Malformed;
                n = std.math.add(usize, n, count) catch return error.Malformed;
                if (n > 255) return error.Malformed;
            }
            offset += length;
        }
        return n;
    }

    /// The section ordinal was validated by sectionCount. A defined nlist value must lie
    /// within that section (a zero-sized symbol may name its end).
    fn definedValueInSection(t: SymbolTable, ordinal: usize, value: u64) error{Malformed}!bool {
        var index = ordinal;
        var offset: usize = 0;
        while (offset < t.commands.len) {
            const cmd = t.commands[offset..];
            const length: usize = word(cmd, 4);
            if (word(cmd, 0) == @intFromEnum(macho.LC.SEGMENT_64)) {
                const count: usize = word(cmd, @offsetOf(macho.segment_command_64, "nsects"));
                if (index <= count) {
                    const section = cmd[@sizeOf(macho.segment_command_64) + (index - 1) * @sizeOf(macho.section_64)..][0..@sizeOf(macho.section_64)];
                    const addr = std.mem.readInt(u64, section[@offsetOf(macho.section_64, "addr")..][0..8], .little);
                    const size = std.mem.readInt(u64, section[@offsetOf(macho.section_64, "size")..][0..8], .little);
                    const end = std.math.add(u64, addr, size) catch return error.Malformed;
                    return value >= addr and value <= end;
                }
                index -= count;
            }
            offset += length;
        }
        return false;
    }
};

/// Null means unsupported format or absent/empty table; malformed recognized metadata fails.
pub fn parse(bytes: []const u8) error{Malformed}!?SymbolTable {
    if (bytes.len < 4 or word(bytes, 0) != macho.MH_MAGIC_64) return null;
    if (bytes.len < header_size) return error.Malformed;
    if (word(bytes, 4) != macho.CPU_TYPE_ARM64 or word(bytes, 12) != macho.MH_OBJECT) return null;

    const commands = try range(bytes, header_size, word(bytes, 20));
    const ncmds: usize = word(bytes, 16);
    if (ncmds > commands.len / command_size) return error.Malformed;
    var offset: usize = 0;
    var table: ?Table = null;
    for (0..ncmds) |_| {
        const header = try range(commands, offset, command_size);
        const length: usize = word(header, 4);
        if (length < command_size or length % 8 != 0) return error.Malformed;
        const command = try range(commands, offset, length);
        if (word(header, 0) == @intFromEnum(macho.LC.SYMTAB)) {
            if (length != symtab_size or table != null) return error.Malformed;
            table = .{ .symoff = word(command, 8), .nsyms = word(command, 12),
                .stroff = word(command, 16), .strsize = word(command, 20) };
        }
        offset += length;
    }
    if (offset != commands.len) return error.Malformed;
    const t = table orelse return null; // An object without a symbol table remains on the existing provider.
    if (t.nsyms == 0) return null; // Empty/stripped table conventions vary; delegate rather than assume.
    const symbytes = std.math.mul(usize, t.nsyms, symbol_size) catch return error.Malformed;
    const after_commands = header_size + commands.len;
    if (t.symoff < after_commands or t.stroff < after_commands) return error.Malformed;
    const symbols = try range(bytes, t.symoff, symbytes);
    const strings = try range(bytes, t.stroff, t.strsize);
    if (t.symoff < t.stroff + strings.len and t.stroff < t.symoff + symbols.len) return error.Malformed;
    if (strings.len == 0 or strings[0] != 0 or strings[strings.len - 1] != 0) return error.Malformed;

    return .{ .commands = commands, .symbols = symbols, .strings = strings, .symoff = t.symoff, .nsyms = t.nsyms };
}

pub const RetainError = error{ OutOfMemory, Malformed, Unsupported, MissingSymbol, DuplicateSymbol, UndefinedSymbol };

/// Set N_NO_DEAD_STRIP for the exact defined symbols emitted by our object writer, and no other bits.
/// The caller supplies source symbol names before the Mach-O underscore prefix. Validate every
/// requested name and table record before touching the output. Never partially mark an object.
pub fn retainDefined(gpa: std.mem.Allocator, bytes: []u8, names: []const []const u8) RetainError!void {
    if (names.len == 0) return;
    const table = (try parse(bytes)) orelse return error.Unsupported;
    if ((word(bytes, @offsetOf(macho.mach_header_64, "flags")) & macho.MH_SUBSECTIONS_VIA_SYMBOLS) == 0) return error.Unsupported;
    const sections = try table.sectionCount();
    if (sections == 0) return error.Malformed;
    var wanted: std.StringHashMapUnmanaged(?usize) = .empty;
    defer wanted.deinit(gpa);
    for (names) |expected| {
        if (expected.len == 0) return error.Malformed;
        const slot = try wanted.getOrPut(gpa, expected);
        if (slot.found_existing) return error.DuplicateSymbol;
        slot.value_ptr.* = null;
    }
    for (0..table.nsyms) |i| {
        const name = try table.name(i); // Validate unrelated records, too.
        if (name.len == 0 or name[0] != '_') continue;
        const target = wanted.getPtr(name[1..]) orelse continue;
        if (target.* != null) return error.DuplicateSymbol;
        const record = table.symbols[i * symbol_size ..][0..symbol_size];
        const ty = record[@offsetOf(macho.nlist_64, "n_type")];
        const section = record[@offsetOf(macho.nlist_64, "n_sect")];
        if (ty & macho.N_STAB != 0 or ty & macho.N_TYPE != macho.N_SECT or section == 0) return error.UndefinedSymbol;
        if (section > sections) return error.Malformed;
        const value = std.mem.readInt(u64, record[@offsetOf(macho.nlist_64, "n_value")..][0..8], .little);
        if (!(try table.definedValueInSection(section, value))) return error.Malformed;
        target.* = table.symoff + i * symbol_size + @offsetOf(macho.nlist_64, "n_desc");
    }
    var offsets = wanted.valueIterator();
    while (offsets.next()) |target| {
        if (target.* == null) return error.MissingSymbol;
    }
    // No failing operations from here: every request was matched exactly once to a definition.
    offsets = wanted.valueIterator();
    while (offsets.next()) |target| {
        const desc = bytes[target.*.?..][0..2];
        std.mem.writeInt(u16, desc, std.mem.readInt(u16, desc, .little) | macho.N_NO_DEAD_STRIP, .little);
    }
}

const test_strings = "\x00_keep\x00_keep_weak\x00_untouched\x00_keep_suffix\x00";
const test_segsize = @sizeOf(macho.segment_command_64) + 2 * @sizeOf(macho.section_64);
const test_symoff = header_size + test_segsize + symtab_size;
const test_stroff = test_symoff + 4 * symbol_size;
const test_size = test_stroff + test_strings.len;

fn put32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn put64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
}

fn put16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn testObject() [test_size]u8 {
    var bytes: [test_size]u8 = @splat(0);
    put32(&bytes, 0, macho.MH_MAGIC_64);
    put32(&bytes, 4, macho.CPU_TYPE_ARM64);
    put32(&bytes, 12, macho.MH_OBJECT);
    put32(&bytes, 16, 2);
    put32(&bytes, 20, test_segsize + symtab_size);
    put32(&bytes, 24, macho.MH_SUBSECTIONS_VIA_SYMBOLS);

    put32(&bytes, header_size, @intFromEnum(macho.LC.SEGMENT_64));
    put32(&bytes, header_size + 4, test_segsize);
    put32(&bytes, header_size + @offsetOf(macho.segment_command_64, "nsects"), 2);
    for (0..2) |i| {
        const section = header_size + @sizeOf(macho.segment_command_64) + i * @sizeOf(macho.section_64);
        put64(&bytes, section + @offsetOf(macho.section_64, "addr"), 0x100 + @as(u64, @intCast(i)) * 0x100);
        put64(&bytes, section + @offsetOf(macho.section_64, "size"), 0x40);
    }
    const cmd = header_size + test_segsize;
    put32(&bytes, cmd, @intFromEnum(macho.LC.SYMTAB));
    put32(&bytes, cmd + 4, symtab_size);
    put32(&bytes, cmd + 8, test_symoff);
    put32(&bytes, cmd + 12, 4);
    put32(&bytes, cmd + 16, test_stroff);
    put32(&bytes, cmd + 20, test_strings.len);

    const offsets = [_]u32{ 1, 1 + "_keep".len + 1, 1 + "_keep".len + 1 + "_keep_weak".len + 1,
        1 + "_keep".len + 1 + "_keep_weak".len + 1 + "_untouched".len + 1 };
    for (offsets, 0..) |strx, i| {
        const record = test_symoff + i * symbol_size;
        put32(&bytes, record, strx);
        bytes[record + @offsetOf(macho.nlist_64, "n_type")] = macho.N_SECT | 1;
        bytes[record + @offsetOf(macho.nlist_64, "n_sect")] = if (i == 1) 2 else 1;
        put64(&bytes, record + @offsetOf(macho.nlist_64, "n_value"), if (i == 1) 0x208 else 0x108 + @as(u64, @intCast(i)) * 8);
        // Preserve unrelated description bits, including weak definition and dynamic reference.
        put16(&bytes, record + @offsetOf(macho.nlist_64, "n_desc"), if (i == 0) 0x10 else if (i == 1) 0x80 else 0x40);
    }
    @memcpy(bytes[test_stroff..], test_strings);
    return bytes;
}

test "retention changes only exact defined Mach-O n_desc bits" {
    var bytes = testObject();
    var expected = bytes;
    put16(&expected, test_symoff + @offsetOf(macho.nlist_64, "n_desc"), 0x30);
    put16(&expected, test_symoff + symbol_size + @offsetOf(macho.nlist_64, "n_desc"), 0xa0);
    try retainDefined(std.testing.allocator, &bytes, &.{ "keep", "keep_weak" });
    try std.testing.expectEqualSlices(u8, &expected, &bytes);
    // Idempotent and does not match keep_suffix.
    try retainDefined(std.testing.allocator, &bytes, &.{ "keep", "keep_weak" });
    try std.testing.expectEqualSlices(u8, &expected, &bytes);
}

fn refusedUnchanged(bytes: *[test_size]u8, names: []const []const u8, expected: RetainError) !void {
    const before = bytes.*;
    try std.testing.expectError(expected, retainDefined(std.testing.allocator, bytes, names));
    try std.testing.expectEqualSlices(u8, &before, bytes);
}

test "retention refuses missing duplicate undefined malformed and unsupported inputs atomically" {
    var bytes = testObject();
    try refusedUnchanged(&bytes, &.{ "keep", "missing" }, error.MissingSymbol);
    try refusedUnchanged(&bytes, &.{ "keep", "keep" }, error.DuplicateSymbol);

    // All requested symbols matched before a malformed unrelated record: still no change.
    bytes = testObject();
    put32(&bytes, test_symoff + 3 * symbol_size, test_strings.len);
    try refusedUnchanged(&bytes, &.{ "keep", "keep_weak" }, error.Malformed);
    bytes = testObject();
    put32(&bytes, test_symoff + 2 * symbol_size, 1);
    try refusedUnchanged(&bytes, &.{"keep"}, error.DuplicateSymbol);
    bytes = testObject();
    bytes[test_symoff + symbol_size + @offsetOf(macho.nlist_64, "n_type")] = 1; // undefined external
    try refusedUnchanged(&bytes, &.{ "keep", "keep_weak" }, error.UndefinedSymbol);
    bytes = testObject();
    bytes[test_symoff + symbol_size + @offsetOf(macho.nlist_64, "n_sect")] = 3;
    try refusedUnchanged(&bytes, &.{"keep_weak"}, error.Malformed);
    bytes = testObject();
    put64(&bytes, test_symoff + symbol_size + @offsetOf(macho.nlist_64, "n_value"), 0x900);
    try refusedUnchanged(&bytes, &.{"keep_weak"}, error.Malformed);
    bytes = testObject();
    put32(&bytes, header_size + @offsetOf(macho.segment_command_64, "nsects"), 3);
    try refusedUnchanged(&bytes, &.{"keep"}, error.Malformed);
    bytes = testObject();
    put32(&bytes, 24, 0);
    try refusedUnchanged(&bytes, &.{"keep"}, error.Unsupported);
    bytes = testObject();
    put32(&bytes, 4, macho.CPU_TYPE_X86_64);
    try refusedUnchanged(&bytes, &.{"keep"}, error.Unsupported);
    bytes = testObject();
    const before = bytes;
    try std.testing.expectError(error.Malformed, retainDefined(std.testing.allocator, bytes[0..bytes.len - 1], &.{"keep"}));
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}
