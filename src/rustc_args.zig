//! rustc's command line, as far as the driver reads it: the options it decides by, in each of their spellings.
//!
//! The driver reads only what it is given: an argument that names a file of more arguments (`@path`) is reported,
//! not opened, and a rule that needs the whole command line does not apply to such a one.

const std = @import("std");

pub const Name = enum { codegen, crate_name, crate_type, emit, out_dir, target, unstable };

const Spelling = struct {
    name: Name,
    /// The option as an argument of its own, its value in the next one.
    separate: []const u8,
    /// What an argument that holds both the option and its value starts with.
    joined: []const u8,
};

const spellings = [_]Spelling{
    .{ .name = .codegen, .separate = "-C", .joined = "-C" },
    .{ .name = .codegen, .separate = "--codegen", .joined = "--codegen=" },
    .{ .name = .crate_name, .separate = "--crate-name", .joined = "--crate-name=" },
    .{ .name = .crate_type, .separate = "--crate-type", .joined = "--crate-type=" },
    .{ .name = .emit, .separate = "--emit", .joined = "--emit=" },
    .{ .name = .out_dir, .separate = "--out-dir", .joined = "--out-dir=" },
    .{ .name = .target, .separate = "--target", .joined = "--target=" },
    .{ .name = .unstable, .separate = "-Z", .joined = "-Z" },
};

pub const Option = struct {
    name: Name,
    value: []const u8,
    /// How many arguments the option and its value take.
    args: usize,
};

/// The option that starts at `args[index]`, if it is one of `spellings`.
pub fn optionAt(args: []const []const u8, index: usize) ?Option {
    const arg = args[index];
    for (spellings) |spelling| {
        if (std.mem.eql(u8, arg, spelling.separate)) {
            if (index + 1 == args.len) return null;
            return .{ .name = spelling.name, .value = args[index + 1], .args = 2 };
        }
        if (std.mem.startsWith(u8, arg, spelling.joined)) {
            return .{ .name = spelling.name, .value = arg[spelling.joined.len..], .args = 1 };
        }
    }
    return null;
}

/// The value of the option `name` in `option` (`name=value`, as `-C` takes them), or `null` if `option` is another
/// one.
pub fn namedValue(option: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, option, name)) return null;
    const rest = option[name.len..];
    if (rest.len == 0 or rest[0] != '=') return null;
    return rest[1..];
}

const response_file_prefix = "@";

/// Whether `arg` names a file that holds more of the command line.
pub fn isResponseFile(arg: []const u8) bool {
    return std.mem.startsWith(u8, arg, response_file_prefix);
}

const testing = std.testing;

test "an option is read in both of its spellings" {
    const args = [_][]const u8{ "-C", "incremental=dir", "-Cmetadata=abc", "--emit=link", "--crate-name", "hello", "hello.rs" };
    const first = optionAt(&args, 0).?;
    try testing.expectEqual(Name.codegen, first.name);
    try testing.expectEqualStrings("incremental=dir", first.value);
    try testing.expectEqual(@as(usize, 2), first.args);
    const joined = optionAt(&args, 2).?;
    try testing.expectEqualStrings("metadata=abc", joined.value);
    try testing.expectEqual(@as(usize, 1), joined.args);
    try testing.expectEqual(Name.emit, optionAt(&args, 3).?.name);
    try testing.expectEqualStrings("hello", optionAt(&args, 4).?.value);
    try testing.expectEqual(@as(?Option, null), optionAt(&args, 6));
}

test "the options the driver decides by are all read" {
    const args = [_][]const u8{ "--crate-type", "bin", "--target=aarch64-apple-darwin", "-Zexport-executable-symbols", "-Z", "threads=1" };
    try testing.expectEqual(Name.crate_type, optionAt(&args, 0).?.name);
    try testing.expectEqualStrings("aarch64-apple-darwin", optionAt(&args, 2).?.value);
    try testing.expectEqualStrings("export-executable-symbols", optionAt(&args, 3).?.value);
    try testing.expectEqualStrings("threads=1", optionAt(&args, 4).?.value);
}

test "an option whose value is missing is no option" {
    const args = [_][]const u8{ "hello.rs", "-C" };
    try testing.expectEqual(@as(?Option, null), optionAt(&args, 1));
}

test "a named value is the text after the name and its equals sign" {
    try testing.expectEqualStrings("dir", namedValue("incremental=dir", "incremental").?);
    try testing.expectEqualStrings("", namedValue("incremental=", "incremental").?);
    try testing.expectEqual(@as(?[]const u8, null), namedValue("incremental", "incremental"));
    try testing.expectEqual(@as(?[]const u8, null), namedValue("incremental-verify-ich=yes", "incremental"));
}

test "a response file is an argument that starts with an at sign" {
    try testing.expect(isResponseFile("@args.txt"));
    try testing.expect(!isResponseFile("hello.rs"));
}
