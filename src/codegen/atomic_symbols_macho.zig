//! Inspect helper names in thin, little-endian ARM64 Mach-O relocatable objects without loading LLVM.
//! This is a narrow symbol-table reader, not an object/link validator. Unrecognized formats remain on LLVM;
//! malformed recognized tables fail rather than silently dropping required helpers.
const std = @import("std");
const atomics = @import("atomics.zig");
const macho = std.macho;

const header_size = @sizeOf(macho.mach_header_64);
const command_size = @sizeOf(macho.load_command);
const symtab_size = @sizeOf(macho.symtab_command);
const symbol_size = @sizeOf(macho.nlist_64);
// Avoid allocating arbitrarily large object files merely to inspect their symbols. Larger objects fall back.
const file_limit = 64 * 1024 * 1024;

const Found = struct {
    used: atomics.Used = @splat(0),
    count: usize = 0,
};
const Table = struct { symoff: usize, nsyms: usize, stroff: usize, strsize: usize };

fn word(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn range(bytes: []const u8, start: usize, size: usize) error{Malformed}![]const u8 {
    if (start > bytes.len or size > bytes.len - start) return error.Malformed;
    return bytes[start..][0..size];
}

/// Null means unsupported. Never publish a partial set if a later symbol or load command is malformed.
pub fn inspect(bytes: []const u8) error{Malformed}!?Found {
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

    var found: Found = .{};
    for (0..t.nsyms) |i| {
        const index: usize = word(symbols, i * symbol_size);
        if (index >= strings.len) return error.Malformed;
        // The final NUL was checked above; each suffix necessarily terminates. The LLVM reader also
        // counts both definitions and references and may count duplicate names, so keep the count.
        const name = strings[index..std.mem.indexOfScalarPos(u8, strings, index, 0).?];
        const helper = atomics.parseName(name) orelse continue;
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
    if (n < 4 or word(&header, 0) != macho.MH_MAGIC_64) return null;
    if (n < header_size) return error.Unreadable;
    if (word(&header, 4) != macho.CPU_TYPE_ARM64 or word(&header, 12) != macho.MH_OBJECT) return null;
    if (stat.size < header_size) return error.Unreadable;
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
