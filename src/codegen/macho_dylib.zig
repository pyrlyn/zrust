//! The libraries a 64-bit Mach-O image needs and the run paths it names, read from its load commands without loading
//! it: enough to tell which file dyld would map for each `@rpath/` library (`llvm_library.foresee`).
const std = @import("std");
const macho = std.macho;
const symbols = @import("macho_symbols.zig");

const word = symbols.word;

pub const Commands = struct {
    /// `LC_RPATH` paths, in the order dyld tries them, as written (`@loader_path/…` included).
    rpaths: []const []const u8,
    /// The libraries it loads, as written in their load commands.
    libraries: []const []const u8,
};

/// How many bytes of an image hold every load command: the header says, and they come first.
pub fn commandsEnd(header: []const u8) error{Malformed}!?usize {
    if (header.len < 4 or word(header, 0) != macho.MH_MAGIC_64) return null;
    if (header.len < symbols.header_size) return error.Malformed;
    return symbols.header_size + @as(usize, word(header, 20));
}

/// The commands of the image whose first bytes, through the end of its load commands, are `bytes`. Null for an image
/// that is not a thin little-endian 64-bit Mach-O; strings point into `bytes`.
pub fn read(gpa: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Malformed }!?Commands {
    const end = try commandsEnd(bytes) orelse return null;
    if (end > bytes.len) return error.Malformed;
    const commands = bytes[symbols.header_size..end];
    const ncmds: usize = word(bytes, 16);
    if (ncmds > commands.len / symbols.command_size) return error.Malformed;

    var rpaths: std.ArrayList([]const u8) = .empty;
    errdefer rpaths.deinit(gpa);
    var libraries: std.ArrayList([]const u8) = .empty;
    errdefer libraries.deinit(gpa);
    var offset: usize = 0;
    for (0..ncmds) |_| {
        if (commands.len - offset < symbols.command_size) return error.Malformed;
        const length: usize = word(commands, offset + 4);
        if (length < symbols.command_size or length % 8 != 0 or length > commands.len - offset) return error.Malformed;
        const command = commands[offset..][0..length];
        const kind = std.enums.fromInt(macho.LC, word(command, 0));
        if (kind) |known| switch (known) {
            .RPATH => try rpaths.append(gpa, try string(command, @sizeOf(macho.rpath_command))),
            .LOAD_DYLIB, .LOAD_WEAK_DYLIB, .REEXPORT_DYLIB, .LAZY_LOAD_DYLIB, .LOAD_UPWARD_DYLIB => {
                try libraries.append(gpa, try string(command, @sizeOf(macho.dylib_command)));
            },
            else => {},
        };
        offset += length;
    }
    const found_rpaths = try rpaths.toOwnedSlice(gpa);
    errdefer gpa.free(found_rpaths);
    return .{ .rpaths = found_rpaths, .libraries = try libraries.toOwnedSlice(gpa) };
}

/// The NUL-terminated string a command points to with the offset at its byte 8, which follows a fixed part of
/// `fixed` bytes.
fn string(command: []const u8, fixed: usize) error{Malformed}![]const u8 {
    if (command.len < fixed) return error.Malformed;
    const start: usize = word(command, 8);
    if (start < fixed or start >= command.len) return error.Malformed;
    const nul = std.mem.indexOfScalarPos(u8, command, start, 0) orelse return error.Malformed;
    return command[start..nul];
}

test read {
    const gpa = std.testing.allocator;
    var image: [symbols.header_size + 32 + 40]u8 = @splat(0);
    std.mem.writeInt(u32, image[0..4], macho.MH_MAGIC_64, .little);
    std.mem.writeInt(u32, image[16..20], 2, .little);
    std.mem.writeInt(u32, image[20..24], 72, .little);
    const rpath = image[symbols.header_size..][0..32];
    std.mem.writeInt(u32, rpath[0..4], @intFromEnum(macho.LC.RPATH), .little);
    std.mem.writeInt(u32, rpath[4..8], 32, .little);
    std.mem.writeInt(u32, rpath[8..12], 12, .little);
    @memcpy(rpath[12..][0..13], "@loader_path\x00");
    const dylib = image[symbols.header_size + 32 ..][0..40];
    std.mem.writeInt(u32, dylib[0..4], @intFromEnum(macho.LC.LOAD_DYLIB), .little);
    std.mem.writeInt(u32, dylib[4..8], 40, .little);
    std.mem.writeInt(u32, dylib[8..12], 24, .little);
    @memcpy(dylib[24..][0..14], "@rpath/libx.dy");

    const found = (try read(gpa, &image)).?;
    defer gpa.free(found.rpaths);
    defer gpa.free(found.libraries);
    try std.testing.expectEqual(1, found.rpaths.len);
    try std.testing.expectEqualStrings("@loader_path", found.rpaths[0]);
    try std.testing.expectEqual(1, found.libraries.len);
    try std.testing.expectEqualStrings("@rpath/libx.dy", found.libraries[0]);

    // A name that runs to the end of its command with no NUL is refused, not read past the command.
    @memset(dylib[38..40], 'x');
    try std.testing.expectError(error.Malformed, read(gpa, &image));
    // So are load commands that run past the bytes there are.
    try std.testing.expectError(error.Malformed, read(gpa, image[0 .. image.len - 8]));
}

test "not Mach-O" {
    try std.testing.expectEqual(null, try read(std.testing.allocator, "\x7fELF\x02\x01\x01\x00"));
}
