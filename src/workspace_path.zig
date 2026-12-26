//! Workspace path remapping so two checkouts of the same sources produce the same
//! ZRMIR, debug info and cache keys. Forge's store does the same with
//! `--remap-path-prefix` and `-Zremap-cwd-prefix` (`docs/WORKSPACE_CACHE.md`).
//!
//! Off when `ZRUST_RELOCATE_WORKSPACE` is `0`/`off`/`false`, when the caller already
//! passed a remap flag, or when no workspace root can be found. A miss never fails
//! a build: rustc then sees the real paths.

const std = @import("std");
const cli = @import("rustc_args.zig");

/// `0`, `off` or `false` leaves paths as rustc received them.
pub const relocate_env = "ZRUST_RELOCATE_WORKSPACE";
/// Placeholder used in crate-cache keys in place of the real workspace root.
pub const key_placeholder = "/zrust-workspace";

const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

/// Whether remapping is asked for. Unset and empty follow `cache_on`: a crate or
/// object cache needs remapped paths for a second checkout, and a build without
/// either keeps real paths.
pub fn relocateEnabled(value: ?[]const u8, cache_on: bool) bool {
    const text = value orelse return cache_on;
    if (text.len == 0) return cache_on;
    if (eql(u8, text, "0") or eql(u8, text, "off") or eql(u8, text, "false")) return false;
    if (eql(u8, text, "1") or eql(u8, text, "on") or eql(u8, text, "true")) return true;
    return cache_on;
}

/// Whether `args` already name a remap, which the driver must not override.
pub fn alreadyRemaps(args: []const []const u8) bool {
    for (args) |arg| {
        if (startsWith(u8, arg, "--remap-path-prefix")) return true;
        if (cli.namedValue(arg, "-Zremap-cwd-prefix") != null) return true;
        if (eql(u8, arg, "-Z") ) continue;
        if (startsWith(u8, arg, "-Z") and startsWith(u8, arg["-Z".len..], "remap-cwd-prefix")) return true;
    }
    var i: usize = 0;
    while (i + 1 < args.len) : (i += 1) {
        if (eql(u8, args[i], "-Z") and startsWith(u8, args[i + 1], "remap-cwd-prefix")) return true;
    }
    return false;
}

/// The directory of the nearest `Cargo.lock` from `start` upwards, else `start` itself
/// when that path exists, else null.
///
/// An absolute `start` keeps its spelling: rustc's arguments spell the workspace the
/// same way, so the root of a checkout under a symbolic link (macOS `/var` and `/tmp`)
/// has to stay unresolved to be found in them.
pub fn rootFrom(arena: std.mem.Allocator, io: std.Io, start: []const u8) ?[]const u8 {
    const real = std.Io.Dir.cwd().realPathFileAlloc(io, start, arena) catch return null;
    var dir: []const u8 = if (std.fs.path.isAbsolute(start)) start else real;
    const original = dir;
    while (true) {
        const lock = std.fs.path.join(arena, &.{ dir, "Cargo.lock" }) catch return original;
        if (std.Io.Dir.cwd().access(io, lock, .{})) |_| return dir else |_| {}
        dir = std.fs.path.dirname(dir) orelse return original;
    }
}

/// The workspace (or package) root rustc should remap, if any.
///
/// Cargo sets `CARGO_MANIFEST_DIR` for every rustc it runs. Walk from there to the
/// lockfile so members of a workspace share one prefix. A standalone `zrust build`
/// or `zrust rustc` has no such variable: remapping stays off so test programs and
/// one-off files keep their real paths.
pub fn findRoot(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, env: *const std.process.Environ.Map) ?[]const u8 {
    _ = args;
    if (env.get("CARGO_MANIFEST_DIR")) |manifest| {
        if (manifest.len != 0) return rootFrom(arena, io, manifest);
    }
    return null;
}

/// rustc flags that remap `root` to `.` in debug info, panic messages and ZRMIR.
/// Empty when remapping does not apply.
pub fn remapFlags(arena: std.mem.Allocator, root: []const u8) ![]const []const u8 {
    const prefix = try std.fmt.allocPrint(arena, "--remap-path-prefix={s}=.", .{root});
    return arena.dupe([]const u8, &.{ prefix, "-Zremap-cwd-prefix=." });
}

/// `path` with `root` replaced by `replacement` when `path` is `root` or under it.
/// The comparison is on UTF-8 bytes; both sides should spell the path the same way.
pub fn rebase(arena: std.mem.Allocator, path: []const u8, root: []const u8, replacement: []const u8) ![]const u8 {
    if (eql(u8, path, root)) return replacement;
    if (path.len > root.len and startsWith(u8, path, root) and path[root.len] == std.fs.path.sep) {
        return std.fmt.allocPrint(arena, "{s}{s}", .{ replacement, path[root.len..] });
    }
    return path;
}

/// Replace every occurrence of `from` in `text` when it is a path prefix: the
/// whole text, or followed by `/` or the end, and not a mid-token fragment.
fn replacePath(arena: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0 or eql(u8, from, to)) return text;
    var out: std.ArrayList(u8) = .empty;
    var rest = text;
    var any = false;
    while (std.mem.indexOf(u8, rest, from)) |at| {
        const after = rest[at + from.len ..];
        const boundary = after.len == 0 or after[0] == std.fs.path.sep or after[0] == '=' or after[0] == ':';
        if (!boundary) {
            try out.appendSlice(arena, rest[0 .. at + from.len]);
            rest = after;
            any = true;
            continue;
        }
        try out.appendSlice(arena, rest[0..at]);
        try out.appendSlice(arena, to);
        rest = after;
        any = true;
    }
    if (!any) return text;
    try out.appendSlice(arena, rest);
    return out.items;
}

/// The rustc command line with workspace and target-directory paths replaced by
/// placeholders, so two checkouts hash the same. `--out-dir`, `-C incremental`
/// and other flags that embed those paths are rewritten too; extra-filename and
/// metadata hashes stay.
pub fn normalizeArg(arena: std.mem.Allocator, arg: []const u8, root: []const u8, target_dir: ?[]const u8) ![]const u8 {
    var out = try replacePath(arena, arg, root, key_placeholder);
    if (target_dir) |dir| {
        if (dir.len != 0) out = try replacePath(arena, out, dir, "/zrust-target");
    }
    return out;
}

test "relocate follows the cache unless it is named on or off" {
    try std.testing.expect(!relocateEnabled(null, false));
    try std.testing.expect(relocateEnabled(null, true));
    try std.testing.expect(!relocateEnabled("", false));
    try std.testing.expect(relocateEnabled("1", false));
    try std.testing.expect(!relocateEnabled("0", true));
    try std.testing.expect(!relocateEnabled("off", true));
    try std.testing.expect(!relocateEnabled("false", true));
}

test "a caller remap is left alone" {
    try std.testing.expect(alreadyRemaps(&.{"--remap-path-prefix=/a=."}));
    try std.testing.expect(alreadyRemaps(&.{ "-Z", "remap-cwd-prefix=." }));
    try std.testing.expect(alreadyRemaps(&.{"-Zremap-cwd-prefix=."}));
    try std.testing.expect(!alreadyRemaps(&.{ "--crate-name", "app", "src/main.rs" }));
}

test "rebase only replaces the workspace prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/zrust-workspace", try rebase(arena, "/src/app", "/src/app", key_placeholder));
    try std.testing.expectEqualStrings("/zrust-workspace/src/lib.rs", try rebase(arena, "/src/app/src/lib.rs", "/src/app", key_placeholder));
    try std.testing.expectEqualStrings("/src/other", try rebase(arena, "/src/other", "/src/app", key_placeholder));
}

test "normalizeArg rewrites the workspace and the target directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings(
        "/zrust-workspace/src/main.rs",
        try normalizeArg(arena, "/ws/src/main.rs", "/ws", "/tmp/target"),
    );
    try std.testing.expectEqualStrings(
        "/zrust-target/debug/deps",
        try normalizeArg(arena, "/tmp/target/debug/deps", "/ws", "/tmp/target"),
    );
    try std.testing.expectEqualStrings(
        "--out-dir=/zrust-target",
        try normalizeArg(arena, "--out-dir=/tmp/target", "/ws", "/tmp/target"),
    );
}

test "findRoot walks to the lockfile" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDir(io, "crate", .default_dir);
    try tmp.dir.createDir(io, "crate/src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Cargo.lock", .data = "# lock\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "crate/Cargo.toml", .data = "[package]\nname=\"x\"\nversion=\"0.1.0\"\n" });
    const crate = try tmp.dir.realPathFileAlloc(io, "crate", arena);
    const lock_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    try env.put("CARGO_MANIFEST_DIR", crate);
    const found = findRoot(arena, io, &.{}, &env).?;
    try std.testing.expectEqualStrings(lock_dir, found);
}

test "standalone rustc is not remapped" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try std.testing.expect(findRoot(arena, io, &.{ "src/main.rs" }, &env) == null);
}
