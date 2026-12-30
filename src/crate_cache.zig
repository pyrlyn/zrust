//! A content-addressed cache of rustc outputs, so a second checkout of the same
//! sources skips rustc. Keys use workspace-relative paths (`workspace_path.zig`).
//! Off unless `ZRUST_CRATE_CACHE` names a directory. A miss never fails a build.
//!
//! The key holds what is known before rustc runs. rustc's dep-info then says what it did read, and a
//! compilation that read anything else is not kept (`reach`).

const std = @import("std");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const workspace = @import("workspace_path.zig");

pub const dir_env = "ZRUST_CRATE_CACHE";
const layout_version = "zrust-crate-cache-4";
const files_dir = "files";
const stderr_name = "stderr";
const stdout_name = "stdout";
const manifest_name = "manifest";

const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const endsWith = std.mem.endsWith;
const Environ = std.process.Environ.Map;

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
    /// rustc says what it read. Without that nothing tells whether the key holds all of it.
    dep_info: bool = false,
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
                    if (std.mem.indexOf(u8, option.value, "dep-info") != null) inv.dep_info = true;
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
        return inv.generates_code and inv.dep_info and !inv.print and inv.out_dir != null and inv.crate_name != null;
    }
};

/// Package variables whose value names the checkout: a crate that reads one belongs to it.
const checkout_env = [_][]const u8{ "CARGO_MANIFEST_DIR", "CARGO_MANIFEST_PATH" };
/// The other variables of a package that Cargo sets for rustc, next to every `CARGO_PKG_*`.
const package_env = [_][]const u8{ "CARGO_BIN_NAME", "CARGO_CRATE_NAME", "OUT_DIR" };
/// Variables of the driver that change what a crate compiles to.
const driver_env = [_][]const u8{ "ZRUST_BACKEND", "ZRUST_DEV_UNIT", "ZRUST_ZRMIR_ONLY" };

fn oneOf(names: []const []const u8, name: []const u8) bool {
    for (names) |known| if (eql(u8, known, name)) return true;
    return false;
}

/// Whether `key` holds the environment variable.
fn keyed(name: []const u8) bool {
    return startsWith(u8, name, "CARGO_PKG_") or oneOf(&checkout_env, name) or oneOf(&package_env, name);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// BLAKE3 of the layout version, the remapped rustc arguments, the crates they link, the package's variables, its
/// sources, and what its build script left. An input that cannot be read is an error: the crate is not cached then.
pub fn key(
    arena: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: *const Environ,
    root: []const u8,
) !cache.Fingerprint {
    var hash = cache.Hasher.init();
    hash.flag(layout_version);
    const target_dir = env.get("CARGO_TARGET_DIR");
    for (args) |arg| {
        if (cli.isResponseFile(arg)) return error.ResponseFile;
        // Remap flags name the real root; the placeholder in other args already covers it.
        if (startsWith(u8, arg, "--remap-path-prefix") or startsWith(u8, arg, "-Zremap-cwd-prefix")) continue;
        hash.flag(try workspace.normalizeArg(arena, arg, root, target_dir));
    }
    const build_dir = std.fs.path.dirname(Invocation.read(args).out_dir orelse "") orelse "";
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (valueOf(args, &i, "--extern", "--extern=")) |value| {
            // The metadata of a crate holds a hash of every crate below it, so the direct ones stand for all.
            const at = std.mem.indexOfScalar(u8, value, '=') orelse continue;
            hash.external(value[0..at], try fileHash(io, value[at + 1 ..]));
        } else if (valueOf(args, &i, "-L", "-L")) |value| {
            if (startsWith(u8, value, "dependency=") or startsWith(u8, value, "crate=")) continue;
            const at = std.mem.indexOfScalar(u8, value, '=');
            const dir = if (at) |equals| value[equals + 1 ..] else value;
            // Native libraries that a build script made. Those of the system are named by the arguments alone.
            if (within(dir, root) or within(dir, target_dir orelse "") or within(dir, build_dir))
                try hashTree(arena, io, &hash, "native", dir, .all);
        }
    }
    try stampFile(arena, io, &hash, "zrust-codegen", env.get("ZRUST_CODEGEN"));
    try stampFile(arena, io, &hash, "zrust-rustc", env.get("ZRUST_RUSTC"));
    for (driver_env) |name| hash.env(name, env.get(name));
    const names = try arena.dupe([]const u8, env.keys());
    std.mem.sort([]const u8, names, {}, lessThan);
    for (names) |name| if (keyed(name)) {
        hash.env(name, try workspace.normalizeArg(arena, env.get(name).?, root, target_dir));
    };
    // Sources: every regular file under the package, except `target`. Paths relative
    // to the workspace root, so a moved checkout keeps the key.
    if (env.get("CARGO_MANIFEST_DIR")) |manifest| {
        try hashTree(arena, io, &hash, try workspace.rebase(arena, manifest, root, ""), manifest, .package);
    }
    if (env.get("OUT_DIR")) |generated| try hashTree(arena, io, &hash, "OUT_DIR", generated, .all);
    return hash.final();
}

/// The value of an option at `args[i.*]` that `rustc_args.zig` does not read, in either spelling. `i` is left at the
/// last argument of the option.
fn valueOf(args: []const []const u8, i: *usize, separate: []const u8, joined: []const u8) ?[]const u8 {
    const arg = args[i.*];
    if (eql(u8, arg, separate)) {
        if (i.* + 1 == args.len) return null;
        i.* += 1;
        return args[i.*];
    }
    return if (startsWith(u8, arg, joined)) arg[joined.len..] else null;
}

/// Whether `path` is `dir` or in it. Nothing is in a directory without a name.
fn within(path: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or !startsWith(u8, path, dir)) return false;
    return path.len == dir.len or std.fs.path.isSep(path[dir.len]) or std.fs.path.isSep(dir[dir.len - 1]);
}

fn fileHash(io: std.Io, path: []const u8) !cache.Fingerprint {
    const gpa = std.heap.page_allocator;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(bytes);
    return cache.contentsHash(bytes);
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

/// What of a directory is an input: all of it, or a package without what is built or kept next to its sources.
const Part = enum { all, package };
const not_sources = [_][]const u8{ "target", ".git" };

/// Every file in `dir_path`, by its contents and its path there, after `label`.
fn hashTree(
    arena: std.mem.Allocator,
    io: std.Io,
    hash: *cache.Hasher,
    label: []const u8,
    dir_path: []const u8,
    part: Part,
) !void {
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    var names: std.ArrayList([]const u8) = .empty;
    while (try it.next(io)) |entry| {
        if (part == .package and oneOf(&not_sources, entry.name)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        const path = try std.fs.path.join(arena, &.{ dir_path, name });
        const inner = try std.fmt.allocPrint(arena, "{s}/{s}", .{ label, name });
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch continue;
        switch (st.kind) {
            .directory => try hashTree(arena, io, hash, inner, path, part),
            .file => hash.source(inner, try fileHash(io, path)),
            else => {},
        }
    }
}

/// Which checkouts the outputs of a compilation can be restored in.
pub const Reach = enum {
    /// It read something the key does not hold.
    none,
    /// It read a path of its checkout.
    checkout,
    all,
};

/// The reach of the compilation that just wrote its dep-info to `inv.out_dir`. The paths in there are relative to the
/// working directory, which Cargo and the driver share with rustc.
pub fn reach(arena: std.mem.Allocator, io: std.Io, inv: Invocation, env: *const Environ) Reach {
    return reachInner(arena, io, inv, env) catch .none;
}

fn reachInner(arena: std.mem.Allocator, io: std.Io, inv: Invocation, env: *const Environ) !Reach {
    const cwd = std.Io.Dir.cwd();
    const package = try cwd.realPathFileAlloc(io, env.get("CARGO_MANIFEST_DIR") orelse return .none, arena);
    const generated: []const u8 = if (env.get("OUT_DIR")) |dir| try cwd.realPathFileAlloc(io, dir, arena) else "";
    var found: Reach = .none;
    for (try matchingOutputs(arena, io, inv)) |output| {
        if (!isDepInfo(output)) continue;
        if (found == .none) found = .all;
        const text = try cwd.readFileAlloc(io, output, arena, .unlimited);
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const env_prefix = "# env-dep:";
            if (startsWith(u8, line, env_prefix)) {
                const pair = line[env_prefix.len..];
                const name = pair[0 .. std.mem.indexOfScalar(u8, pair, '=') orelse pair.len];
                if (!keyed(name)) return .none;
                if (oneOf(&checkout_env, name)) found = .checkout;
            } else if (line[0] != '#' and endsWith(u8, line, ":")) {
                const source = try cwd.realPathFileAlloc(io, line[0 .. line.len - 1], arena);
                if (within(source, generated)) continue;
                if (!within(source, package)) return .none;
                var parts = std.mem.tokenizeAny(u8, source[package.len..], "/\\");
                while (parts.next()) |name| if (oneOf(&not_sources, name)) return .none;
            }
        }
    }
    return found;
}

fn isDepInfo(path: []const u8) bool {
    return endsWith(u8, path, ".d");
}

fn hexKey(digest: cache.Fingerprint) [cache.fingerprint_len * 2]u8 {
    return std.fmt.bytesToHex(digest, .lower);
}

/// The key of a compilation that belongs to one checkout.
fn checkoutKey(digest: cache.Fingerprint, root: []const u8, target_dir: ?[]const u8) cache.Fingerprint {
    var hash = cache.Hasher.init();
    hash.external(root, digest);
    hash.flag(target_dir orelse "");
    return hash.final();
}

/// Whether `bytes` name the workspace or the target directory, as they are spelled or resolved.
fn namesCheckout(
    arena: std.mem.Allocator,
    io: std.Io,
    bytes: []const u8,
    root: []const u8,
    target_dir: ?[]const u8,
) bool {
    for ([_][]const u8{ root, target_dir orelse "" }) |path| {
        if (path.len == 0) continue;
        if (std.mem.indexOf(u8, bytes, path) != null) return true;
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, path, arena) catch continue;
        if (std.mem.indexOf(u8, bytes, real) != null) return true;
    }
    return false;
}

fn entryDir(arena: std.mem.Allocator, cache_root: []const u8, digest: cache.Fingerprint) ![]const u8 {
    const hex = hexKey(digest);
    return std.fs.path.join(arena, &.{ cache_root, hex[0..2], hex[2..] });
}

/// Whether the path that `after` follows ends there, in dep-info or in rustc's messages. In `/w/app-target` or
/// `/w/app\\ copy` (dep-info escapes a space) the name goes on, so `/w/app` is no prefix of it. This holds wherever
/// `workspace_path.zig` sees a boundary in an argument: a path that the key leaves out has to be left out here too.
fn endsPath(after: []const u8) bool {
    if (after.len == 0) return true;
    return switch (after[0]) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', 0x80...0xff => false,
        '\\' => !startsWith(u8, after, "\\ "),
        else => true,
    };
}

fn rewrite(arena: std.mem.Allocator, bytes: []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (from.len == 0 or eql(u8, from, to)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var rest = bytes;
    while (std.mem.indexOf(u8, rest, from)) |at| {
        const after = rest[at + from.len ..];
        try out.appendSlice(arena, rest[0..at]);
        try out.appendSlice(arena, if (endsPath(after)) to else from);
        rest = after;
    }
    try out.appendSlice(arena, rest);
    return out.items;
}

fn toPlaceholders(arena: std.mem.Allocator, text: []const u8, root: []const u8, target_dir: ?[]const u8) ![]const u8 {
    const out = try rewrite(arena, text, root, workspace.key_placeholder);
    return if (target_dir) |dir| rewrite(arena, out, dir, "/zrust-target") else out;
}

fn fromPlaceholders(arena: std.mem.Allocator, text: []const u8, root: []const u8, target_dir: ?[]const u8) ![]const u8 {
    const out = try rewrite(arena, text, workspace.key_placeholder, root);
    return if (target_dir) |dir| rewrite(arena, out, "/zrust-target", dir) else out;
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

/// Restore a cached compilation into `inv.out_dir`: one that any checkout can have, or this one's. Null on a miss.
pub fn fetch(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    root: []const u8,
    target_dir: ?[]const u8,
) ?Stored {
    for ([_]cache.Fingerprint{ digest, checkoutKey(digest, root, target_dir) }) |entry| {
        if (fetchInner(arena, io, cache_root, entry, inv, root, target_dir) catch null) |stored| return stored;
    }
    return null;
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
        // Only the dep-info is text. In anything else a path of another length would move what follows it, and any
        // change would break a signature.
        const data = if (isDepInfo(name)) try fromPlaceholders(arena, bytes, root, target_dir) else bytes;
        if (std.fs.path.dirname(dest)) |parent| std.Io.Dir.cwd().createDirPath(io, parent) catch {};
        // A new file, as rustc makes one: the old one can be a hard link, or a program that macOS knows the
        // signature of.
        std.Io.Dir.cwd().deleteFile(io, dest) catch {};
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dest, .data = data }) catch return null;
        std.Io.Dir.cwd().setFilePermissions(io, dest, .fromMode(mode), .{}) catch {};
    }
    const stderr = blk: {
        const path = try std.fs.path.join(arena, &.{ dir, stderr_name });
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch break :blk "";
        break :blk try fromPlaceholders(arena, bytes, root, target_dir);
    };
    const stdout = blk: {
        const path = try std.fs.path.join(arena, &.{ dir, stdout_name });
        break :blk std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch "";
    };
    return .{ .stderr = stderr, .stdout = stdout };
}

/// Keep the outputs of a successful compilation, for the checkouts it can be restored in. Failures are ignored.
pub fn store(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    env: *const Environ,
    root: []const u8,
    stderr: []const u8,
    stdout: []const u8,
) void {
    storeInner(arena, io, cache_root, digest, inv, env, root, stderr, stdout) catch {};
}

fn storeInner(
    arena: std.mem.Allocator,
    io: std.Io,
    cache_root: []const u8,
    digest: cache.Fingerprint,
    inv: Invocation,
    env: *const Environ,
    root: []const u8,
    stderr: []const u8,
    stdout: []const u8,
) !void {
    const cwd = std.Io.Dir.cwd();
    const target_dir = env.get("CARGO_TARGET_DIR");
    var for_all = switch (reach(arena, io, inv, env)) {
        .none => return,
        .checkout => false,
        .all => true,
    };
    const outputs = try matchingOutputs(arena, io, inv);
    const contents = try arena.alloc([]const u8, outputs.len);
    for (outputs, contents) |path, *bytes| {
        bytes.* = try cwd.readFileAlloc(io, path, arena, .unlimited);
        if (isDepInfo(path)) {
            bytes.* = try toPlaceholders(arena, bytes.*, root, target_dir);
        } else if (namesCheckout(arena, io, bytes.*, root, target_dir)) for_all = false;
    }
    const dir = try entryDir(arena, cache_root, if (for_all) digest else checkoutKey(digest, root, target_dir));
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp-{s}", .{ dir, std.fmt.bytesToHex(&nonce, .lower) });
    // Also when another process stored first, and the rename fails.
    errdefer cwd.deleteTree(io, tmp) catch {};
    try cwd.createDirPath(io, try std.fs.path.join(arena, &.{ tmp, files_dir }));
    var names: std.ArrayList(u8) = .empty;
    for (outputs, contents) |path, bytes| {
        const name = std.fs.path.basename(path);
        try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, files_dir, name }), .data = bytes });
        const mode = (try cwd.statFile(io, path, .{})).permissions.toMode();
        try names.print(arena, "{s}\t{o}\n", .{ name, mode });
    }
    const stderr_store = try toPlaceholders(arena, stderr, root, target_dir);
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, stderr_name }), .data = stderr_store });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, stdout_name }), .data = stdout });
    try cwd.writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ tmp, manifest_name }), .data = names.items });
    try cwd.rename(tmp, cwd, dir, io);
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
    const untracked = Invocation.read(&.{ "--crate-name", "probe", "--emit=link", "--out-dir", "/tmp/deps" });
    try std.testing.expect(!untracked.cacheable());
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

test "rewrite leaves a sibling whose name starts with the prefix" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "/w/app-target/a.d", "/w/app2", "/w/app_b/x", "/w/app.old/x", "/w/app\\ copy/x", "/w/app\xc3\xa9/x" }) |sibling| {
        try std.testing.expectEqualStrings(sibling, try rewrite(arena, sibling, "/w/app", "/p"));
    }
    // How a path ends in dep-info, in rustc's JSON messages and in what it renders for people.
    for ([_][]const u8{ "", "/src/a.rs", ":", " ", "\n", "\r\n", "\"", "\\n", "\\\"", "=", ")", "`", "'" }) |end| {
        const text = try std.mem.concat(arena, u8, &.{ "/w/app", end });
        try std.testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "/p", end }), try rewrite(arena, text, "/w/app", "/p"));
    }
}

test "a target directory beside the workspace is restored as the new checkout's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const cache_root = try std.fs.path.join(arena, &.{ base, "cache" });
    var a: TestPackage = try .init(arena, io, tmp.dir, "app");
    const b: TestPackage = try .init(arena, io, tmp.dir, "second");
    // The name of the target directory starts with the name of the workspace.
    const a_target = try std.mem.concat(arena, u8, &.{ a.root, "-target" });
    const b_target = try std.fs.path.join(arena, &.{ base, "elsewhere" });
    try a.env.put("CARGO_TARGET_DIR", a_target);
    const dep_info = "{s}/debug/deps/probe-abc: {s}/src/main.rs\n\n{s}/src/main.rs:\n";
    try a.write(arena, io, "target/deps/probe-abc.d", try std.fmt.allocPrint(arena, dep_info, .{ a_target, a.root, a.root }));
    try a.write(arena, io, "target/deps/probe-abc", "a program");
    const digest: cache.Fingerprint = @splat(9);
    store(arena, io, cache_root, digest, a.inv, &a.env, a.root, "", "");
    _ = fetch(arena, io, cache_root, digest, b.inv, b.root, b_target) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, dep_info, .{ b_target, b.root, b.root }),
        try b.read(arena, io, "target/deps/probe-abc.d"),
    );
}

/// A package `name` in `dir`, and the environment Cargo compiles it in.
const TestPackage = struct {
    root: []const u8,
    out_dir: []const u8,
    env: Environ,
    inv: Invocation,

    fn init(arena: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, name: []const u8) !TestPackage {
        try dir.createDirPath(io, try std.fs.path.join(arena, &.{ name, "src" }));
        try dir.createDirPath(io, try std.fs.path.join(arena, &.{ name, "target/deps" }));
        const root = try dir.realPathFileAlloc(io, name, arena);
        const out_dir = try std.fs.path.join(arena, &.{ root, "target/deps" });
        var env: Environ = .init(arena);
        try env.put("CARGO_MANIFEST_DIR", root);
        try env.put("CARGO_PKG_NAME", "probe");
        const inv: Invocation = .{
            .crate_name = "probe",
            .extra_filename = "-abc",
            .out_dir = out_dir,
            .generates_code = true,
            .dep_info = true,
        };
        const package: TestPackage = .{ .root = root, .out_dir = out_dir, .env = env, .inv = inv };
        try package.write(arena, io, "src/main.rs", "fn main() {}\n");
        return package;
    }

    fn path(package: TestPackage, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        return std.fs.path.join(arena, &.{ package.root, name });
    }

    fn write(package: TestPackage, arena: std.mem.Allocator, io: std.Io, name: []const u8, data: []const u8) !void {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try package.path(arena, name), .data = data });
    }

    fn read(package: TestPackage, arena: std.mem.Allocator, io: std.Io, name: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(io, try package.path(arena, name), arena, .unlimited);
    }

    /// The key of the package with `libdep.rlib` linked in.
    fn keyWithDependency(package: TestPackage, arena: std.mem.Allocator, io: std.Io) !cache.Fingerprint {
        const dep = try std.fmt.allocPrint(arena, "dep={s}/target/deps/libdep.rlib", .{package.root});
        return key(arena, io, &.{ "--crate-name", "probe", "--extern", dep }, &package.env, package.root);
    }
};

test "a stored compilation is restored with the new checkout's paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache_root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "cache" });
    const a: TestPackage = try .init(arena, io, tmp.dir, "a");
    const b: TestPackage = try .init(arena, io, tmp.dir, "longer");
    try a.write(arena, io, "target/deps/probe-abc.d", try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{a.root}));
    try a.write(arena, io, "target/deps/probe-abc", "a program /zrust-workspace");
    const digest: cache.Fingerprint = @splat(7);
    store(arena, io, cache_root, digest, a.inv, &a.env, a.root, "ok\n", "");
    const restored = fetch(arena, io, cache_root, digest, b.inv, b.root, null) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("ok\n", restored.stderr);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{b.root}),
        try b.read(arena, io, "target/deps/probe-abc.d"),
    );
    try std.testing.expectEqualStrings("a program /zrust-workspace", try b.read(arena, io, "target/deps/probe-abc"));
}

test "a compilation that holds its checkout is restored only there, byte for byte" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache_root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "cache" });
    const a: TestPackage = try .init(arena, io, tmp.dir, "a");
    const b: TestPackage = try .init(arena, io, tmp.dir, "longer");
    const source = try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{a.root});
    const program = try std.fmt.allocPrint(arena, "a program of {s}", .{a.root});
    // By the bytes of the program, and by what rustc says that it read.
    const read_path = try std.mem.concat(arena, u8, &.{ source, "# env-dep:CARGO_MANIFEST_DIR=", a.root, "\n" });
    for ([_][2][]const u8{ .{ source, program }, .{ read_path, "a program" } }, 0..) |outputs, n| {
        const digest: cache.Fingerprint = @splat(@intCast(n));
        try a.write(arena, io, "target/deps/probe-abc.d", outputs[0]);
        try a.write(arena, io, "target/deps/probe-abc", outputs[1]);
        store(arena, io, cache_root, digest, a.inv, &a.env, a.root, "", "");
        try std.testing.expect(fetch(arena, io, cache_root, digest, b.inv, b.root, null) == null);
        try a.write(arena, io, "target/deps/probe-abc", "");
        try std.testing.expect(fetch(arena, io, cache_root, digest, a.inv, a.root, null) != null);
        try std.testing.expectEqualStrings(outputs[1], try a.read(arena, io, "target/deps/probe-abc"));
    }
}

test "a compilation that read what the key does not hold is not stored" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: TestPackage = try .init(arena, io, tmp.dir, "a");
    const b: TestPackage = try .init(arena, io, tmp.dir, "b");
    try a.write(arena, io, "target/made.rs", "");
    const cases = [_]struct { []const u8, Reach }{
        .{ try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{a.root}), .all },
        .{ "# env-dep:CARGO_PKG_DESCRIPTION=\n", .all },
        .{ "# env-dep:CARGO_MANIFEST_DIR=/a\n", .checkout },
        .{ "# env-dep:HOME=/a\n", .none },
        .{ "# env-dep:UNSET\n", .none },
        .{ try std.fmt.allocPrint(arena, "{s}/src/main.rs:\n", .{b.root}), .none },
        .{ try std.fmt.allocPrint(arena, "{s}/target/made.rs:\n", .{a.root}), .none },
        .{ try std.fmt.allocPrint(arena, "{s}/src/gone.rs:\n", .{a.root}), .none },
    };
    for (cases) |case| {
        try a.write(arena, io, "target/deps/probe-abc.d", case[0]);
        try std.testing.expectEqual(case[1], reach(arena, io, a.inv, &a.env));
    }
    // What a build script made is an input of its own.
    const made = try std.fmt.allocPrint(arena, "{s}/target/made.rs:\n", .{a.root});
    try a.write(arena, io, "target/deps/probe-abc.d", made);
    try a.env.put("OUT_DIR", try a.path(arena, "target"));
    try std.testing.expectEqual(Reach.all, reach(arena, io, a.inv, &a.env));
    try std.Io.Dir.cwd().deleteFile(io, try a.path(arena, "target/deps/probe-abc.d"));
    try std.testing.expectEqual(Reach.none, reach(arena, io, a.inv, &a.env));
}

test "linked crates, generated files and package variables are part of the key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: TestPackage = try .init(arena, io, tmp.dir, "a");
    var b: TestPackage = try .init(arena, io, tmp.dir, "b");
    // A crate that is not there leaves no key at all.
    try std.testing.expectError(error.FileNotFound, a.keyWithDependency(arena, io));
    try std.testing.expectError(error.ResponseFile, key(arena, io, &.{"@args"}, &a.env, a.root));
    for ([_]*TestPackage{ &a, &b }) |package| {
        try package.write(arena, io, "target/deps/libdep.rlib", "old");
        try package.write(arena, io, "target/made.rs", "old");
        try package.env.put("OUT_DIR", try package.path(arena, "target"));
        try package.env.put("CARGO_PKG_DESCRIPTION", "old");
    }
    const old = try a.keyWithDependency(arena, io);
    try std.testing.expectEqual(old, try b.keyWithDependency(arena, io));
    try b.write(arena, io, "target/made.rs", "new");
    try std.testing.expect(!eql(u8, &old, &try b.keyWithDependency(arena, io)));
    try b.write(arena, io, "target/made.rs", "old");
    try b.env.put("CARGO_PKG_DESCRIPTION", "new");
    try std.testing.expect(!eql(u8, &old, &try b.keyWithDependency(arena, io)));
    try b.env.put("CARGO_PKG_DESCRIPTION", "old");
    try b.env.put("ZRUST_BACKEND", "llvm");
    try std.testing.expect(!eql(u8, &old, &try b.keyWithDependency(arena, io)));
    // Apart from the generated files, which hold the crate here.
    _ = a.env.swapRemove("OUT_DIR");
    const linked = try a.keyWithDependency(arena, io);
    try a.write(arena, io, "target/deps/libdep.rlib", "new");
    try std.testing.expect(!eql(u8, &linked, &try a.keyWithDependency(arena, io)));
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
    var env_a: Environ = .init(arena);
    try env_a.put("CARGO_MANIFEST_DIR", a);
    try env_a.put("CARGO_PKG_NAME", "x");
    var env_b: Environ = .init(arena);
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
