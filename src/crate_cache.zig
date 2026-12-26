//! A content-addressed cache of rustc outputs, so a second checkout of the same
//! sources skips rustc. Keys use workspace-relative paths (`workspace_path.zig`).
//! Off unless `ZRUST_CRATE_CACHE` names a directory. A miss never fails a build.

const std = @import("std");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const workspace = @import("workspace_path.zig");

pub const dir_env = "ZRUST_CRATE_CACHE";
const layout_version = "zrust-crate-cache-2";
const files_dir = "files";
const stderr_name = "stderr";
const stdout_name = "stdout";
const manifest_name = "manifest";

const eql = std.mem.eql;
const startsWith = std.mem.startsWith;

/// Empty, unset or `0`/`off` leaves the cache off.
pub fn enabled(value: ?[]const u8) bool {
    const text = value orelse return false;
    if (text.len == 0) return false;
    return !(eql(u8, text, "0") or eql(u8, text, "off") or eql(u8, text, "false"));
}

pub const Invocation = struct {
    crate_name: ?[]const u8 = null,
    extra_filename: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
    /// rustc is asked only for metadata or prints, not objects: do not cache those.
    generates_code: bool = false,
    print: bool = false,

    pub fn read(args: []const []const u8) Invocation {
        var inv: Invocation = .{};
        var i: usize = 0;
        while (i < args.len) {
            const option = cli.optionAt(args, i) orelse {
                if (eql(u8, args[i], "--print") or startsWith(u8, args[i], "--print=")) inv.print = true;
                i += 1;
                continue;
            };
            switch (option.name) {
                .crate_name => inv.crate_name = option.value,
                .out_dir => inv.out_dir = option.value,
                .emit => {
                    if (std.mem.indexOf(u8, option.value, "link") != null or
                        std.mem.indexOf(u8, option.value, "obj") != null)
                        inv.generates_code = true;
                },
                .codegen => {
                    if (cli.namedValue(option.value, "extra-filename")) |extra| inv.extra_filename = extra;
                },
                else => {},
            }
            i += option.args;
        }
        return inv;
    }

    pub fn cacheable(inv: Invocation) bool {
        return inv.generates_code and !inv.print and inv.out_dir != null and inv.crate_name != null;
    }
};

/// BLAKE3 of the layout version, the remapped rustc arguments, and the package sources.
pub fn key(
    arena: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: *const std.process.Environ.Map,
    root: []const u8,
) !cache.Fingerprint {
    var hash = cache.Hasher.init();
    hash.flag(layout_version);
    const target_dir = env.get("CARGO_TARGET_DIR");
    for (args) |arg| {
        // Remap flags name the real root; the placeholder in other args already covers it.
        if (startsWith(u8, arg, "--remap-path-prefix") or startsWith(u8, arg, "-Zremap-cwd-prefix")) continue;
        hash.flag(try workspace.normalizeArg(arena, arg, root, target_dir));
    }
    try stampFile(arena, io, &hash, "zrust-codegen", env.get("ZRUST_CODEGEN"));
    try stampFile(arena, io, &hash, "zrust-rustc", env.get("ZRUST_RUSTC"));
    if (env.get("CARGO_PKG_NAME")) |name| hash.env("CARGO_PKG_NAME", name);
    if (env.get("CARGO_PKG_VERSION")) |ver| hash.env("CARGO_PKG_VERSION", ver);
    if (env.get("CARGO_PKG_FEATURES")) |feat| hash.env("CARGO_PKG_FEATURES", feat);
    // Sources: every regular file under the package, except `target`. Paths relative
    // to the workspace root, so a moved checkout keeps the key.
    if (env.get("CARGO_MANIFEST_DIR")) |manifest| {
        try hashTree(arena, io, &hash, root, manifest);
    }
    return hash.final();
}

fn stampFile(
    arena: std.mem.Allocator,
    io: std.Io,
    hash: *cache.Hasher,
    name: []const u8,
    path: ?[]const u8,
) !void {
    const file = path orelse return;
    const st = std.Io.Dir.cwd().statFile(io, file, .{}) catch {
        hash.external(name, cache.contentsHash(file));
        return;
    };
    const stamp = try std.fmt.allocPrint(arena, "{s}\n{d} {d}", .{ file, st.size, st.mtime.nanoseconds });
    hash.external(name, cache.contentsHash(stamp));
}

fn hashTree(arena: std.mem.Allocator, io: std.Io, hash: *cache.Hasher, root: []const u8, dir_path: []const u8) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (it.next(io) catch null) |entry| {
        if (eql(u8, entry.name, "target") or eql(u8, entry.name, ".git")) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    for (names.items) |name| {
        const path = try std.fs.path.join(arena, &.{ dir_path, name });
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        switch (st.kind) {
            .directory => try hashTree(arena, io, hash, root, path),
            .file => {
                const relative = try workspace.rebase(arena, path, root, "");
                const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch continue;
                hash.source(relative, cache.contentsHash(bytes));
            },
            else => {},
        }
    }
}

fn hexKey(digest: cache.Fingerprint) [cache.fingerprint_len * 2]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

fn entryDir(arena: std.mem.Allocator, cache_root: []const u8, digest: cache.Fingerprint) ![]const u8 {
    const hex = hexKey(digest);
    return std.fs.path.join(arena, &.{ cache_root, hex[0..2], hex[2..] });
}

fn rewrite(arena: std.mem.Allocator, bytes: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0 or eql(u8, from, to)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var rest = bytes;
    while (std.mem.indexOf(u8, rest, from)) |at| {
        try out.appendSlice(arena, rest[0..at]);
        try out.appendSlice(arena, to);
        rest = rest[at + from.len ..];
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

/// Files in `out_dir` whose names contain the crate and extra-filename.
fn matchingOutputs(arena: std.mem.Allocator, io: std.Io, inv: Invocation) ![]const []const u8 {
    const out_dir = inv.out_dir orelse return &.{};
    const crate = inv.crate_name orelse return &.{};
    const extra = inv.extra_filename orelse "";
    var dir = std.Io.Dir.cwd().openDir(io, out_dir, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.name, crate) == null) continue;
        if (extra.len != 0 and std.mem.indexOf(u8, entry.name, extra) == null) continue;
        try names.append(arena, try std.fs.path.join(arena, &.{ out_dir, entry.name }));
    }
    return names.items;
}

pub const Stored = struct {
    stderr: []const u8,
    stdout: []const u8,
};

/// Restore a cached compilation into `inv.out_dir`. Null on a miss.
pub fn fetch(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    root: []const u8,
    target_dir: ?[]const u8,
) ?Stored {
    return fetchInner(arena, io, cache_root, digest, inv, root, target_dir) catch null;
}

fn fetchInner(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    root: []const u8,
    target_dir: ?[]const u8,
) !?Stored {
    const dir = try entryDir(arena, cache_root, digest);
    const manifest_path = try std.fs.path.join(arena, &.{ dir, manifest_name });
    const manifest = std.Io.Dir.cwd().readFileAlloc(io, manifest_path, arena, .limited(1 << 20)) catch return null;
    const dest_dir = inv.out_dir orelse return null;
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var name = line;
        var mode: std.posix.mode_t = 0o644;
        if (std.mem.indexOfScalar(u8, line, '\t')) |tab| {
            name = line[0..tab];
            mode = std.fmt.parseInt(std.posix.mode_t, line[tab + 1 ..], 8) catch 0o644;
        }
        const src = try std.fs.path.join(arena, &.{ dir, files_dir, name });
        const dest = try std.fs.path.join(arena, &.{ dest_dir, name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, src, arena, .unlimited) catch return null;
        var rewritten = try rewrite(arena, bytes, workspace.key_placeholder, root);
        if (target_dir) |td| rewritten = try rewrite(arena, rewritten, "/zrust-target", td);
        if (std.fs.path.dirname(dest)) |parent| std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = rewritten }) catch return null;
        std.Io.Dir.cwd().setFilePermissions(io, dest, .fromMode(mode), .{}) catch {};
    }
    const stderr = blk: {
        const path = try std.fs.path.join(arena, &.{ dir, stderr_name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch break :blk "";
        var rewritten = try rewrite(arena, bytes, workspace.key_placeholder, root);
        if (target_dir) |td| rewritten = try rewrite(arena, rewritten, "/zrust-target", td);
        break :blk rewritten;
    };
    const stdout = blk: {
        const path = try std.fs.path.join(arena, &.{ dir, stdout_name });
        break :blk std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch "";
    };
    return .{ .stderr = stderr, .stdout = stdout };
}

/// Keep the outputs of a successful compilation. Failures are ignored.
pub fn store(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    root: []const u8,
    target_dir: ?[]const u8,
    stderr: []const u8,
    stdout: []const u8,
) void {
    storeInner(arena, io, cache_root, digest, inv, root, target_dir, stderr, stdout) catch {};
}

fn storeInner(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    root: []const u8,
    target_dir: ?[]const u8,
    stderr: []const u8,
    stdout: []const u8,
) !void {
    const dir = try entryDir(arena, cache_root, digest);
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp-{s}", .{ dir, std.fmt.bytesToHex(&nonce, .lower) });
    std.Io.Dir.cwd().createDirPath(io, try std.fs.path.join(arena, &.{ tmp, files_dir })) catch return;
    const outputs = try matchingOutputs(arena, io, inv);
    var names: std.ArrayList(u8) = .empty;
    for (outputs) |path| {
        const name = std.fs.path.basename(path);
        const dest = try std.fs.path.join(arena, &.{ tmp, files_dir, name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch continue;
        var rewritten = try rewrite(arena, bytes, root, workspace.key_placeholder);
        if (target_dir) |td| rewritten = try rewrite(arena, rewritten, td, "/zrust-target");
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = rewritten }) catch continue;
        const mode = (std.Io.Dir.cwd().statFile(io, path, .{}) catch null);
        const bits: std.posix.mode_t = if (mode) |st| st.permissions.toMode() else 0o644;
        try names.print(arena, "{s}\t{o}\n", .{ name, bits });
    }
    if (names.items.len == 0) return;
    var stderr_store = try rewrite(arena, stderr, root, workspace.key_placeholder);
    if (target_dir) |td| stderr_store = try rewrite(arena, stderr_store, td, "/zrust-target");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, stderr_name }), .data = stderr_store });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, stdout_name }), .data = stdout });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, manifest_name }), .data = names.items });
    if (std.fs.path.dirname(dir)) |parent| std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    std.Io.Dir.cwd().rename(tmp, std.Io.Dir.cwd(), dir, io) catch {
        // Another process stored first; drop ours.
        std.Io.Dir.cwd().deleteTree(io, tmp) catch {};
    };
}

test "only code-generating rustc command lines are cached" {
    const meta = Invocation.read(&.{ "--crate-name", "p", "--emit=metadata", "--out-dir", "/o" });
    try std.testing.expect(!meta.cacheable());
    const print = Invocation.read(&.{ "--print", "cfg", "--crate-name", "p" });
    try std.testing.expect(!print.cacheable());
    const link = Invocation.read(&.{
        "--crate-name", "probe", "--emit=dep-info,link", "-Cextra-filename=-abc", "--out-dir", "/tmp/deps",
    });
    try std.testing.expect(link.cacheable());
    try std.testing.expectEqualStrings("probe", link.crate_name.?);
    try std.testing.expectEqualStrings("-abc", link.extra_filename.?);
}

test "rewrite replaces every occurrence of a prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try rewrite(arena, "/ws/src/a.rs: /ws/src/b.rs", "/ws", "/zrust-workspace");
    try std.testing.expectEqualStrings("/zrust-workspace/src/a.rs: /zrust-workspace/src/b.rs", out);
}

test "a stored compilation is restored with the new checkout's paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cache_root = try std.fs.path.join(arena, &.{ root, "cache" });
    const out_dir = try std.fs.path.join(arena, &.{ root, "deps" });
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    const object = try std.fs.path.join(arena, &.{ out_dir, "probe-abc.d" });
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = object,
        .data = try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{root}),
    });
    const inv = Invocation{
        .crate_name = "probe",
        .extra_filename = "-abc",
        .out_dir = out_dir,
        .generates_code = true,
    };
    const digest: cache.Fingerprint = @splat(7);
    store(arena, io, cache_root, digest, inv, root, null, "ok\n", "");
    try std.Io.Dir.cwd().deleteFile(io, object);
    const restored = fetch(arena, io, cache_root, digest, inv, root, null) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ok\n", restored.stderr);
    const got = try std.Io.Dir.cwd().readFileAlloc(io, object, arena, .unlimited);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{root}), got);
}

test "two workspace roots share a source key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDir(io, "a", .default_dir);
    try tmp.dir.createDir(io, "a/src", .default_dir);
    try tmp.dir.createDir(io, "b", .default_dir);
    try tmp.dir.createDir(io, "b/src", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "a/src/lib.rs", .data = "pub fn f() {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/src/lib.rs", .data = "pub fn f() {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a/Cargo.toml", .data = "[package]\nname=\"x\"\nversion=\"0.1.0\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b/Cargo.toml", .data = "[package]\nname=\"x\"\nversion=\"0.1.0\"\n" });
    const a = try tmp.dir.realPathFileAlloc(io, "a", arena);
    const b = try tmp.dir.realPathFileAlloc(io, "b", arena);
    var env_a: std.process.Environ.Map = .init(arena);
    try env_a.put("CARGO_MANIFEST_DIR", a);
    try env_a.put("CARGO_PKG_NAME", "x");
    var env_b: std.process.Environ.Map = .init(arena);
    try env_b.put("CARGO_MANIFEST_DIR", b);
    try env_b.put("CARGO_PKG_NAME", "x");
    try env_a.put("CARGO_TARGET_DIR", try std.fs.path.join(arena, &.{ a, "target" }));
    try env_b.put("CARGO_TARGET_DIR", try std.fs.path.join(arena, &.{ b, "target" }));
    const args = [_][]const u8{ "--crate-name", "x", "--out-dir", try std.fs.path.join(arena, &.{ a, "target" }), a };
    const ka = try key(arena, io, &args, &env_a, a);
    const args_b = [_][]const u8{ "--crate-name", "x", "--out-dir", try std.fs.path.join(arena, &.{ b, "target" }), b };
    const kb = try key(arena, io, &args_b, &env_b, b);
    try std.testing.expectEqualSlices(u8, &ka, &kb);
}
