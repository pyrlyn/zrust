//! Project inputs use content hashes of private snapshots. For the installed
//! toolchain use the same file identity and coarse-clock guard as object memos.
const std = @import("std");
const Memo = @import("digests.zig").Memo;
const cache = @import("../frontend_cache.zig");
const hashFile = @import("../cargo_set.zig").hashFile;
const objects = @import("../object_cache.zig");
const target = @import("../cargo.zig").target;
const toolchain = @import("build_options").rust_toolchain;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Env = std.process.Environ.Map;
const Path = std.fs.path;
const Bytes = []const u8;

// Only the probe replies travel across processes. Recompute the installation
// identity from the current files, including additions to the target libdir.
pub const Queries = struct {
    compiler: Bytes = "",
    cc: Bytes = "",
    ld: Bytes = "",
    sdk: Bytes = "",

    fn inspect(arena: Allocator, io: std.Io, env: *const Env, rustc: []const Bytes) !Queries {
        const print = try std.mem.concat(arena, Bytes, &.{
            rustc, &.{ "--target=" ++ target, "--print=sysroot", "--print=target-libdir", "--print=cfg" },
        });
        return .{
            .compiler = try query(arena, io, print),
            .cc = try query(arena, io, &.{ "/usr/bin/xcrun", "--find", "cc" }),
            .ld = try query(arena, io, &.{ "/usr/bin/xcrun", "--find", "ld" }),
            .sdk = env.get("SDKROOT") orelse try query(arena, io, &.{ "/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path" }),
        };
    }
};

pub const Cache = struct {
    path: []const u8,
    env: *const Env,
    shim: []const u8,

    memo: ?*Memo = null,
    worker: ?Bytes = null,
    installation: ?cache.Hasher = null,
    required_key: ?cache.Fingerprint = null,
    record: ?*Queries = null,
    replay: ?Queries = null,

    pub fn identity(self: Cache, arena: Allocator, io: std.Io, rustc: []const []const u8) !cache.Hasher {
        if (self.installation) |base| return base;
        var hash = cache.Hasher.init();
        hash.codegen("zrust-mir-adapter-1");
        hash.target(target);
        hash.toolchain(toolchain);
        for (rustc) |arg| hash.flag(arg);
        // Include overrides even if a replacement wrapper reports the same version.
        if (rustc.len == 1) {
            try Dir.cwd().access(io, rustc[0], .{ .execute = true });
            try content(&hash, self.memo, io, rustc[0]);
        }
        for ([_][]const u8{ try std.process.executablePathAlloc(io, arena), self.shim }) |path|
            try content(&hash, self.memo, io, path);
        if (self.worker) |worker| try content(&hash, self.memo, io, worker);
        for ([_][]const u8{
            "PATH",         "SDKROOT",           "DEVELOPER_DIR",              "MACOSX_DEPLOYMENT_TARGET",
            "LIBRARY_PATH", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "RUSTUP_TOOLCHAIN",
        }) |name| hash.env(name, self.env.get(name));

        const replies = self.replay orelse try Queries.inspect(arena, io, self.env, rustc);
        hash.toolchain(replies.compiler);
        var lines = std.mem.splitScalar(u8, replies.compiler, '\n');
        const root = lines.first();
        const libdir = lines.next() orelse return error.InvalidAdapterToolchain;
        if (!std.fs.path.isAbsolute(root) or !std.fs.path.isAbsolute(libdir)) return error.InvalidAdapterToolchain;

        // Include the host driver, LLVM and all target libraries, including
        // additions/removals that could change rustc's sysroot search.
        var installed: std.ArrayList([]const u8) = .empty;
        try installed.append(arena, try std.fs.path.join(arena, &.{ root, "bin/rustc" }));
        for ([_][]const u8{ try std.fs.path.join(arena, &.{ root, "lib" }), libdir }) |path| {
            const dir = try Dir.cwd().openDir(io, path, .{ .iterate = true });
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (entry.kind != .file and entry.kind != .sym_link) continue;
                try installed.append(arena, try std.fs.path.join(arena, &.{ path, entry.name }));
            }
        }
        // The binaries under /usr/bin are stubs for the selected developer tools.
        try installed.appendSlice(arena, &.{ replies.cc, replies.ld, try Path.join(arena, &.{ replies.sdk, "SDKSettings.plist" }) });
        std.mem.sort([]const u8, installed.items, {}, lessThan);
        try installationFiles(&hash, io, "mir-adapter-installation", installed.items);
        if (self.record) |record| record.* = replies;
        return hash;
    }
};

fn content(hash: *cache.Hasher, memo: ?*Memo, io: std.Io, path: Bytes) !void {
    const stamp = objects.Stamp.of(io, path) orelse return error.InvalidAdapterToolchain;
    hash.external(path, try Memo.digest(memo, io, path, stamp));
}

fn installationFiles(hash: *cache.Hasher, io: std.Io, domain: Bytes, paths: []const Bytes) !void {
    var question = objects.Question.init(domain);
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    for (paths) |file| {
        const stamp = objects.Stamp.of(io, file) orelse return error.InvalidAdapterToolchain;
        question.file(file, stamp);
        if (!stamp.settled(now)) hash.external(file, try hashFile(io, Dir.cwd(), file));
    }
    hash.toolchain(&question.final());
}

// A new executable in an earlier PATH directory changes what the runner
// would launch, even if the PATH string and the old binary are unchanged.
fn rustupPath(arena: Allocator, io: std.Io, env: *const Env) !Bytes {
    var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse return error.InvalidAdapterToolchain, ':');
    while (dirs.next()) |dir| {
        const path = try Path.join(arena, &.{ dir, "rustup" });
        Dir.cwd().access(io, path, .{ .execute = true }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => continue,
            else => return err,
        };
        return path;
    }
    return error.InvalidAdapterToolchain;
}

pub fn rustupHome(arena: Allocator, env: *const Env) !Bytes {
    return env.get("RUSTUP_HOME") orelse try Path.join(arena, &.{ env.get("HOME") orelse return error.InvalidAdapterToolchain, ".rustup" });
}

// The ordinary adapter path has already queried the active developer tools
// and started Cargo. Only the warm receipt needs evidence for skipping both.
pub fn tools(arena: Allocator, io: std.Io, env: *const Env, queries: Queries, memo: ?*Memo) !cache.Fingerprint {
    var hash = cache.Hasher.init();
    for ([_]Bytes{ "PATH", "HOME", "RUSTUP_HOME", "RUSTUP_TOOLCHAIN", "DEVELOPER_DIR", "SDKROOT", "TOOLCHAINS" }) |key|
        hash.env(key, env.get(key));
    const home = try rustupHome(arena, env);
    const root = try Path.join(arena, &.{ home, "toolchains", toolchain ++ "-" ++ target });
    // A rustup proxy in the caller may select a different toolchain from
    // Cargo. Its probe cannot vouch for the compiler used by the wrapper.
    var lines = std.mem.splitScalar(u8, queries.compiler, '\n');
    if (!std.mem.eql(u8, root, lines.first())) return error.InvalidAdapterToolchain;
    const cargo = try Path.join(arena, &.{ root, "bin/cargo" });
    const settings = try Path.join(arena, &.{ home, "settings.toml" });
    const rustup = try rustupPath(arena, io, env);
    const binaries = [_]Bytes{ cargo, "/usr/bin/xcrun", "/usr/bin/cc", "/usr/bin/ld" };
    try installationFiles(&hash, io, "mir-warm-tools", &binaries);
    // A PATH entry can be a mutable wrapper just like ZRUST_RUSTC.
    for ([_]Bytes{ rustup, settings }) |file| try content(&hash, memo, io, file);

    for ([_]Bytes{ queries.cc, queries.ld, queries.sdk }) |path|
        if (!Path.isAbsolute(path)) return error.InvalidAdapterToolchain;
    const developer = env.get("DEVELOPER_DIR") orelse "/var/db/xcode_select_link";
    const sdks = Path.dirname(queries.sdk) orelse return error.InvalidAdapterToolchain;
    const sdk = env.get("SDKROOT") orelse try Path.join(arena, &.{ sdks, "MacOSX.sdk" });
    for ([_]Bytes{ rustup, cargo, developer, sdk, queries.cc, queries.ld, queries.sdk }) |path|
        hash.env(path, try Dir.cwd().realPathFileAlloc(io, path, arena));
    return hash.final();
}

fn query(arena: Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const child = try std.process.run(arena, io, .{ .argv = argv });
    if (child.term != .exited or child.term.exited != 0) return error.InvalidAdapterToolchain;
    return std.mem.trimEnd(u8, child.stdout, "\r\n");
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
