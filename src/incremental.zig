//! Whether rustc compiles a crate incrementally (`-C incremental`), which the driver decides for each compilation.
//!
//! Cargo asks for incremental compilation of every crate of a workspace. rustc's incremental data makes the rebuild of
//! a large crate faster; for a small one it costs disk space and time and buys nothing
//! (docs/perf/2026-12-incremental-choice.md). So a crate under `min_size` is compiled without it. A crate's size is
//! what the shim recorded when it last compiled the crate.
//!
//! Nothing here touches the disk or runs rustc: the command line and the recorded text come from the caller, so the
//! rules can be tested on their own.

const std = @import("std");

/// `auto`, `always` or `never`: see `Mode`.
pub const mode_env = "ZRUST_INCREMENTAL";

/// Names the file the shim writes the crate's size to, for the driver to read before the crate's next compilation.
pub const size_file_env = "ZRUST_CRATE_SIZE_FILE";

/// The directory of the recorded sizes, inside the directory `-C incremental` names. rustc only looks there for the
/// directory of the crate it compiles, which is named after the crate and a hash.
pub const sizes_dir = "zrust-crate-sizes";

/// The smallest crate rustc compiles incrementally, in the unit of rustc's own size estimate of a codegen unit
/// (roughly, MIR statements); the shim adds a fixed size for each body of the crate (`BODY_SIZE` in
/// shim/src/backend.rs). docs/perf/2026-12-incremental-choice.md has the measurements it comes from.
pub const min_size: u64 = 75_000;

/// The longest text of a recorded size: a `u64` in decimal and the newline after it.
const size_text_max = std.fmt.count("{d}\n", .{std.math.maxInt(u64)});

/// How much of the file of a size to read: one byte more than a size has, so that a longer file is seen to be one.
pub const size_read_limit = size_text_max + 1;

pub const Mode = enum {
    /// A crate is compiled incrementally if the command line asks for it and the crate is at least `min_size`.
    auto,
    /// What the command line says.
    always,
    /// No crate is compiled incrementally.
    never,

    /// The mode `value` names; unset and empty are `auto`. `null` for a value that is none of the names.
    pub fn parse(value: ?[]const u8) ?Mode {
        const text = value orelse return .auto;
        if (text.len == 0) return .auto;
        return std.meta.stringToEnum(Mode, text);
    }
};

/// What a rustc command line says of the crate, as far as the choice needs it.
pub const Command = struct {
    crate_name: ?[]const u8 = null,
    /// The directory of `-C incremental`; the last one, as rustc takes it.
    incremental: ?[]const u8 = null,
    /// Whether the compilation generates code. One that only writes metadata (`cargo check`) never reaches the shim,
    /// so no size is recorded for it.
    generates_code: bool = true,
    /// Part of the command line is in a file (`@path`), which is not read here.
    response_file: bool = false,

    pub fn read(args: []const []const u8) Command {
        var command: Command = .{};
        var emits = false;
        var emits_code = false;
        var index: usize = 0;
        while (index < args.len) {
            const option = optionAt(args, index) orelse {
                if (std.mem.startsWith(u8, args[index], response_file_prefix)) command.response_file = true;
                index += 1;
                continue;
            };
            switch (option.name) {
                .crate_name => command.crate_name = option.value,
                .codegen => if (codegenValue(option.value, incremental_option)) |dir| {
                    command.incremental = dir;
                },
                .emit => {
                    emits = true;
                    if (emitsCode(option.value)) emits_code = true;
                },
            }
            index += option.args;
        }
        command.generates_code = !emits or emits_code;
        return command;
    }
};

/// The path of the file that holds the size of the crate `args` compile, or `null` if the choice does not apply:
/// the compilation is not incremental or generates no code, or the command line does not say which crate it is.
/// The crate is told from the others of a build as rustc tells it: by its name and its `-C metadata`.
pub fn sizeFile(arena: std.mem.Allocator, args: []const []const u8, command: Command) !?[]const u8 {
    const dir = command.incremental orelse return null;
    const crate_name = command.crate_name orelse return null;
    if (command.response_file or !command.generates_code or !isNamePart(crate_name)) return null;

    var name: std.ArrayList(u8) = .empty;
    try name.appendSlice(arena, crate_name);
    var index: usize = 0;
    while (index < args.len) {
        const option = optionAt(args, index) orelse {
            index += 1;
            continue;
        };
        index += option.args;
        if (option.name != .codegen) continue;
        const metadata = codegenValue(option.value, metadata_option) orelse continue;
        if (!isNamePart(metadata)) return null;
        try name.append(arena, name_separator);
        try name.appendSlice(arena, metadata);
    }
    return try std.fs.path.join(arena, &.{ dir, sizes_dir, name.items });
}

/// `args` without `-C incremental`.
pub fn without(arena: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var kept: std.ArrayList([]const u8) = try .initCapacity(arena, args.len);
    var index: usize = 0;
    while (index < args.len) {
        const taken = if (optionAt(args, index)) |option| taken: {
            if (option.name == .codegen and codegenValue(option.value, incremental_option) != null) {
                index += option.args;
                continue;
            }
            break :taken option.args;
        } else 1;
        kept.appendSliceAssumeCapacity(args[index..][0..taken]);
        index += taken;
    }
    return kept.items;
}

/// The size `text` records: digits and the newline that ends them, nothing else. A file cut short has no newline and
/// is no size, rather than a smaller one.
pub fn parseSize(text: []const u8) ?u64 {
    if (text.len < 2 or text[text.len - 1] != '\n') return null;
    const digits = text[0 .. text.len - 1];
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseUnsigned(u64, digits, 10) catch null;
}

/// Whether a crate of the recorded `size` is compiled incrementally under `auto`. A crate never compiled has none:
/// it is compiled without, which is the faster first compilation, and is known from then on.
pub fn keeps(size: ?u64) bool {
    return (size orelse return false) >= min_size;
}

const response_file_prefix = "@";
const incremental_option = "incremental";
const metadata_option = "metadata";
const name_separator = '-';

const OptionName = enum { codegen, crate_name, emit };

const Spelling = struct {
    name: OptionName,
    /// The option as an argument of its own, its value in the next one.
    separate: []const u8,
    /// What an argument that holds both the option and its value starts with.
    joined: []const u8,
};

const spellings = [_]Spelling{
    .{ .name = .codegen, .separate = "-C", .joined = "-C" },
    .{ .name = .codegen, .separate = "--codegen", .joined = "--codegen=" },
    .{ .name = .crate_name, .separate = "--crate-name", .joined = "--crate-name=" },
    .{ .name = .emit, .separate = "--emit", .joined = "--emit=" },
};

const Option = struct {
    name: OptionName,
    value: []const u8,
    /// How many arguments the option and its value take.
    args: usize,
};

/// The option that starts at `args[index]`, if it is one of `spellings`.
fn optionAt(args: []const []const u8, index: usize) ?Option {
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

/// The value of the codegen option `name` in `option` (`name=value`), or `null` if `option` is another one.
fn codegenValue(option: []const u8, name: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, option, name)) return null;
    const rest = option[name.len..];
    if (rest.len == 0 or rest[0] != '=') return null;
    return rest[1..];
}

/// The kinds of output that need no code: rustc does not run its code generator for a compilation that asks for
/// nothing else.
const codeless_emits = [_][]const u8{ "metadata", "dep-info" };

/// Whether one `--emit` value, a list of kinds each with an optional `=path`, asks for an output that needs code.
fn emitsCode(value: []const u8) bool {
    var kinds = std.mem.splitScalar(u8, value, ',');
    while (kinds.next()) |entry| {
        const kind = entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse entry.len];
        const codeless = for (codeless_emits) |name| {
            if (std.mem.eql(u8, kind, name)) break true;
        } else false;
        if (!codeless) return true;
    }
    return false;
}

/// Whether `text` can be part of a file's name as it is: the command line is not trusted to name a file elsewhere.
fn isNamePart(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

const testing = std.testing;

/// What Cargo passes for a test target of a workspace's crate, in its spellings.
const cargo_args = [_][]const u8{
    "--crate-name",         "sync_mutex",               "--edition=2021", "tokio/tests/sync_mutex.rs",
    "--emit=dep-info,link", "-C",                       "debuginfo=2",    "--test",
    "-C",                   "metadata=0123456789ab",    "-C",             "extra-filename=-fedcba9876543210",
    "--out-dir",            "/t/debug/deps",            "-C",             "incremental=/t/debug/incremental",
    "-L",                   "dependency=/t/debug/deps",
};

test "the mode is one of three names, and auto when nothing is said" {
    try testing.expectEqual(Mode.auto, Mode.parse(null).?);
    try testing.expectEqual(Mode.auto, Mode.parse("").?);
    try testing.expectEqual(Mode.always, Mode.parse("always").?);
    try testing.expectEqual(Mode.never, Mode.parse("never").?);
    try testing.expectEqual(@as(?Mode, null), Mode.parse("1"));
    try testing.expectEqual(@as(?Mode, null), Mode.parse("Auto"));
}

test "a Cargo command line names the crate, the directory and that code is generated" {
    const command: Command = .read(&cargo_args);
    try testing.expectEqualStrings("sync_mutex", command.crate_name.?);
    try testing.expectEqualStrings("/t/debug/incremental", command.incremental.?);
    try testing.expect(command.generates_code);
    try testing.expect(!command.response_file);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const file = (try sizeFile(arena.allocator(), &cargo_args, command)).?;
    const expected = try std.fs.path.join(arena.allocator(), &.{ "/t/debug/incremental", sizes_dir, "sync_mutex-0123456789ab" });
    try testing.expectEqualStrings(expected, file);
}

test "every spelling of the options is read" {
    const joined: Command = .read(&.{ "--crate-name=a", "-Cincremental=inc", "--emit", "metadata,link=out", "a.rs" });
    try testing.expectEqualStrings("a", joined.crate_name.?);
    try testing.expectEqualStrings("inc", joined.incremental.?);
    try testing.expect(joined.generates_code);

    const long: Command = .read(&.{ "--codegen", "incremental=one", "--codegen=incremental=two", "a.rs" });
    try testing.expectEqualStrings("two", long.incremental.?);
    try testing.expectEqual(@as(?[]const u8, null), long.crate_name);

    const other: Command = .read(&.{ "-C", "incremental-verify-ich=yes", "-Cincremental", "a.rs", "-C" });
    try testing.expectEqual(@as(?[]const u8, null), other.incremental);
}

test "a compilation that only writes metadata generates no code" {
    try testing.expect(!Command.read(&.{ "--emit=dep-info,metadata", "a.rs" }).generates_code);
    try testing.expect(!Command.read(&.{ "--emit", "metadata=a.rmeta", "a.rs" }).generates_code);
    try testing.expect(Command.read(&.{ "--emit=dep-info,metadata", "--emit=obj", "a.rs" }).generates_code);
    try testing.expect(Command.read(&.{"a.rs"}).generates_code);
}

test "the choice does not apply to a crate the command line does not identify" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_][]const []const u8{
        // Not incremental.
        &.{ "--crate-name", "a", "a.rs" },
        // No name: rustc takes it from the file or the source, which is not read here.
        &.{ "-Cincremental=inc", "a.rs" },
        // Only metadata: the shim does not run.
        &.{ "--crate-name", "a", "-Cincremental=inc", "--emit=metadata", "a.rs" },
        &.{ "--crate-name", "a", "-Cincremental=inc", "@args" },
        // Names that would leave the directory of the sizes.
        &.{ "--crate-name", "../a", "-Cincremental=inc", "a.rs" },
        &.{ "--crate-name", "a", "-Cincremental=inc", "-Cmetadata=../../b", "a.rs" },
        &.{ "--crate-name", "a", "-Cincremental=inc", "-Cmetadata=", "a.rs" },
    };
    for (cases) |args| {
        try testing.expectEqual(@as(?[]const u8, null), try sizeFile(arena.allocator(), args, .read(args)));
    }

    // Without `-C metadata` the name alone tells the crate, as for rustc.
    const plain = [_][]const u8{ "--crate-name", "a", "-Cincremental=inc", "a.rs" };
    const expected = try std.fs.path.join(arena.allocator(), &.{ "inc", sizes_dir, "a" });
    try testing.expectEqualStrings(expected, (try sizeFile(arena.allocator(), &plain, .read(&plain))).?);
}

test "without drops -C incremental in every spelling and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const args = [_][]const u8{
        "a.rs",                       "-C", "incremental=one",            "-Cdebuginfo=2", "-Cincremental=two", "--codegen", "incremental=three",
        "--codegen=incremental=four", "-C", "incremental-verify-ich=yes", "--crate-name",  "-C",                "-C",
    };
    const kept = try without(arena.allocator(), &args);
    const expected = [_][]const u8{ "a.rs", "-Cdebuginfo=2", "-C", "incremental-verify-ich=yes", "--crate-name", "-C", "-C" };
    try testing.expectEqual(expected.len, kept.len);
    for (expected, kept) |want, got| try testing.expectEqualStrings(want, got);

    const cargo = try without(arena.allocator(), &cargo_args);
    try testing.expectEqual(cargo_args.len - 2, cargo.len);
    try testing.expectEqual(@as(?[]const u8, null), Command.read(cargo).incremental);
}

test "a recorded size is digits and a newline" {
    try testing.expectEqual(@as(?u64, 0), parseSize("0\n"));
    try testing.expectEqual(@as(?u64, 123456), parseSize("123456\n"));
    try testing.expectEqual(@as(?u64, std.math.maxInt(u64)), parseSize("18446744073709551615\n"));
    try testing.expectEqual(size_text_max, "18446744073709551615\n".len);
    for ([_][]const u8{ "", "\n", "123456", "12 \n", "1_000\n", "+5\n", "-5\n", "5\n\n", "18446744073709551616\n", "5\r\n" }) |text| {
        try testing.expectEqual(@as(?u64, null), parseSize(text));
    }
}

test "a crate is compiled incrementally from min_size on, and not before its size is known" {
    try testing.expect(!keeps(null));
    try testing.expect(!keeps(0));
    try testing.expect(!keeps(min_size - 1));
    try testing.expect(keeps(min_size));
    try testing.expect(keeps(std.math.maxInt(u64)));
}
