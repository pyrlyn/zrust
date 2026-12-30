//! Inspect helper names in relocatable objects without loading LLVM: thin, little-endian ARM64 Mach-O and 64-bit
//! little-endian ELF. This is a narrow symbol-table reader, not an object/link validator. Unrecognized formats remain
//! on LLVM; malformed recognized tables fail rather than silently dropping required helpers.
const std = @import("std");
const atomics = @import("atomics.zig");
const elf = std.elf;
const macho = std.macho;

const symbols = @import("macho_symbols.zig");
const header_size = symbols.header_size;
const symtab_size = symbols.symtab_size;
const symbol_size = symbols.symbol_size;
const word = symbols.word;
// Avoid allocating arbitrarily large object files merely to inspect their symbols. Larger objects fall back.
const file_limit = 64 * 1024 * 1024;

const Found = struct {
    used: atomics.Used = @splat(0),
    count: usize = 0,
};

/// Null means unsupported. Never publish a partial set if a later symbol or load command is malformed.
pub fn inspect(bytes: []const u8) error{Malformed}!?Found {
    if (std.mem.startsWith(u8, bytes, elf.MAGIC)) return inspectElf(bytes);
    const table = (try symbols.parse(bytes)) orelse return null;
    var found: Found = .{};
    for (0..table.nsyms) |i| {
        // The LLVM reader also counts both definitions and references and may count duplicate names.
        const helper = atomics.parseName(try table.name(i)) orelse continue;
        atomics.mark(&found.used, helper);
        found.count += 1;
    }
    return found;
}

const Ehdr = elf.Elf64.Ehdr;
const Shdr = elf.Elf64.Shdr;
const Sym = elf.Elf64.Sym;

/// `T` at `offset`, in the byte order of the file and wherever it is aligned.
fn read(comptime T: type, bytes: []const u8, offset: u64) error{Malformed}!T {
    var value: T = undefined;
    @memcpy(std.mem.asBytes(&value), try range(bytes, offset, @sizeOf(T)));
    if (@import("builtin").cpu.arch.endian() == .big) std.mem.byteSwapAllFields(T, &value);
    return value;
}

fn range(bytes: []const u8, offset: u64, size: u64) error{Malformed}![]const u8 {
    if (offset > bytes.len or size > bytes.len - offset) return error.Malformed;
    return bytes[@intCast(offset)..][0..@intCast(size)];
}

fn supportedElf(header: []const u8) bool {
    return header.len >= 18 and std.mem.startsWith(u8, header, elf.MAGIC) and header[elf.EI.CLASS] == elf.ELFCLASS64 and
        header[elf.EI.DATA] == elf.ELFDATA2LSB and std.mem.readInt(u16, header[16..18], .little) == @backingInt(elf.ET.REL);
}

/// Null too when there are more sections than the header can count, or no symbols.
fn inspectElf(bytes: []const u8) error{Malformed}!?Found {
    if (!supportedElf(bytes)) return null;
    const header = try read(Ehdr, bytes, 0);
    if (header.shnum == 0) return null;
    if (header.shentsize != @sizeOf(Shdr)) return error.Malformed;
    const sections = try range(bytes, header.shoff, @as(u64, header.shnum) * @sizeOf(Shdr));
    const table = for (0..header.shnum) |i| {
        const section = try read(Shdr, sections, i * @sizeOf(Shdr));
        if (section.type == .SYMTAB) break section;
    } else return null;
    if (table.entsize != @sizeOf(Sym) or table.size % @sizeOf(Sym) != 0 or table.link >= header.shnum) return error.Malformed;
    const names = try read(Shdr, sections, @as(u64, table.link) * @sizeOf(Shdr));
    if (names.type != .STRTAB) return error.Malformed;
    const strings = try range(bytes, names.offset, names.size);
    if (strings.len == 0 or strings[strings.len - 1] != 0) return error.Malformed;
    const entries = try range(bytes, table.offset, table.size);
    var found: Found = .{};
    for (0..entries.len / @sizeOf(Sym)) |i| {
        const symbol = try read(Sym, entries, i * @sizeOf(Sym));
        if (symbol.name >= strings.len) return error.Malformed;
        const helper = atomics.parseName(std.mem.sliceTo(strings[symbol.name..], 0)) orelse continue;
        atomics.mark(&found.used, helper);
        found.count += 1;
    }
    return found;
}

/// Read-only, bounded file read. Unsupported inputs retain the existing LLVM reader.
pub fn add(io: std.Io, registry: *atomics.Registry, path: []const u8) error{ OutOfMemory, Unreadable }!?usize {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return error.Unreadable;
    defer file.close(io);
    const stat = file.stat(io) catch return error.Unreadable;
    if (stat.kind != .file or stat.size > file_limit) return null;
    // For unsupported formats do not duplicate LLVM's complete object read.
    var header: [header_size]u8 = undefined;
    const n = file.readPositionalAll(io, &header, 0) catch return error.Unreadable;
    if (!supportedElf(header[0..n])) {
        if (n < 4 or word(&header, 0) != macho.MH_MAGIC_64) return null;
        if (n < header_size) return error.Unreadable;
        if (word(&header, 4) != macho.CPU_TYPE_ARM64 or word(&header, 12) != macho.MH_OBJECT) return null;
        if (stat.size < header_size) return error.Unreadable;
    }
    const allocator = std.heap.page_allocator;
    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(bytes);
    if ((file.readPositionalAll(io, bytes, 0) catch return error.Unreadable) != bytes.len) return error.Unreadable;
    const found = inspect(bytes) catch return error.Unreadable;
    if (found) |result| {
        registry.merge(&result.used);
        return result.count;
    }
    return null;
}

fn put(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

test "Mach-O helper names include defined and undefined symbols, with transactional malformed rejection" {
    const strings = "\x00___zrust_atomic_xadd_64_acquire\x00_unrelated\x00___zrust_atomic_load_8_relaxed\x00";
    const symoff = header_size + symtab_size;
    const stroff = symoff + 3 * symbol_size;
    var bytes: [stroff + strings.len]u8 = @splat(0);
    put(&bytes, 0, macho.MH_MAGIC_64);
    put(&bytes, 4, macho.CPU_TYPE_ARM64);
    put(&bytes, 12, macho.MH_OBJECT);
    put(&bytes, 16, 1);
    put(&bytes, 20, symtab_size);
    put(&bytes, header_size, @intFromEnum(macho.LC.SYMTAB));
    put(&bytes, header_size + 4, symtab_size);
    put(&bytes, header_size + 8, symoff);
    put(&bytes, header_size + 12, 3);
    put(&bytes, header_size + 16, stroff);
    put(&bytes, header_size + 20, strings.len);
    @memcpy(bytes[stroff..], strings);
    put(&bytes, symoff, 1);
    bytes[symoff + 4] = 0x01; // external undefined reference
    put(&bytes, symoff + symbol_size, 1 + "___zrust_atomic_xadd_64_acquire".len + 1);
    put(&bytes, symoff + 2 * symbol_size, 1 + "___zrust_atomic_xadd_64_acquire".len + 1 + "_unrelated".len + 1);
    bytes[symoff + 2 * symbol_size + 4] = 0x0f; // external section definition
    var expected: atomics.Used = @splat(0);
    atomics.mark(&expected, .{ .op = .xadd, .bits = 64, .ordering = .acquire });
    atomics.mark(&expected, .{ .op = .load, .bits = 8, .ordering = .relaxed });
    const found = (try inspect(&bytes)).?;
    try std.testing.expectEqual(@as(usize, 2), found.count);
    try std.testing.expectEqual(expected, found.used);

    try std.testing.expectError(error.Malformed, inspect(bytes[0 .. bytes.len - 1]));
    var bad = bytes;
    put(&bad, symoff + 2 * symbol_size, strings.len);
    try std.testing.expectError(error.Malformed, inspect(&bad));
    bad = bytes;
    put(&bad, header_size + 4, 0);
    try std.testing.expectError(error.Malformed, inspect(&bad));
    bad = bytes;
    put(&bad, header_size + 12, 0xffffffff);
    try std.testing.expectError(error.Malformed, inspect(&bad));
    bad = bytes;
    put(&bad, header_size + 16, symoff);
    try std.testing.expectError(error.Malformed, inspect(&bad));
    bad = bytes;
    bad[bad.len - 1] = 'x';
    try std.testing.expectError(error.Malformed, inspect(&bad));
    bad = bytes;
    put(&bad, 4, macho.CPU_TYPE_X86_64);
    try std.testing.expectEqual(null, try inspect(&bad));
    try std.testing.expectEqual(null, try inspect("\x7fELF"));
    bad = bytes;
    put(&bad, header_size + 12, 0);
    try std.testing.expectEqual(null, try inspect(&bad));
}

test "file inspection does not modify registry on unreadable or unsupported headers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(std.testing.allocator, ".zig-cache/tmp/{s}/object.o", .{tmp.sub_path});
    defer std.testing.allocator.free(path);
    var registry: atomics.Registry = .{};
    const baseline = registry.snapshot();
    try tmp.dir.writeFile(io, .{ .sub_path = "object.o", .data = "\x7fELF" });
    try std.testing.expectEqual(null, try add(io, &registry, path));
    try std.testing.expectEqual(baseline, registry.snapshot());
    try tmp.dir.writeFile(io, .{ .sub_path = "object.o", .data = "\xcf\xfa\xed\xfe" });
    try std.testing.expectError(error.Unreadable, add(io, &registry, path));
    try std.testing.expectEqual(baseline, registry.snapshot());
}
