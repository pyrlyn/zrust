//! Project inputs use content hashes of private snapshots. For the installed
//! toolchain use the same file identity and coarse-clock guard as object memos.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const hashFile = @import("../cargo_set.zig").hashFile;
const objects = @import("../object_cache.zig");
const target = @import("../cargo.zig").target;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

pub const Cache = struct {
    path: []const u8,
    env: *const std.process.Environ.Map,
    shim: []const u8,

    installation: ?cache.Hasher = null,

    pub fn identity(self: Cache, arena: Allocator, io: std.Io, rustc: []const []const u8) !cache.Hasher {
        if (self.installation) |base| return base;
        var hash = cache.Hasher.init();
        hash.codegen("zrust-mir-adapter-1");
        hash.target(target);
        hash.toolchain(@import("build_options").rust_toolchain);
        for (rustc) |arg| hash.flag(arg);
        // Include overrides even if a replacement wrapper reports the same version.
        if (rustc.len == 1) hash.external(rustc[0], try hashFile(io, Dir.cwd(), rustc[0]));
        for ([_][]const u8{ try std.process.executablePathAlloc(io, arena), self.shim }) |path|
            hash.external(path, try hashFile(io, Dir.cwd(), path));
        for ([_][]const u8{
            "PATH",         "SDKROOT",           "DEVELOPER_DIR",              "MACOSX_DEPLOYMENT_TARGET",
            "LIBRARY_PATH", "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH", "RUSTUP_TOOLCHAIN",
        }) |name| hash.env(name, self.env.get(name));

        const print = try std.mem.concat(arena, []const u8, &.{
            rustc, &.{ "--target=" ++ target, "--print=sysroot", "--print=target-libdir", "--print=cfg" },
        });
        const output = try query(arena, io, print);
        hash.toolchain(output);
        var lines = std.mem.splitScalar(u8, output, '\n');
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
        for ([_][]const u8{ "cc", "ld" }) |tool|
            try installed.append(arena, try query(arena, io, &.{ "/usr/bin/xcrun", "--find", tool }));
        const sdk = self.env.get("SDKROOT") orelse try query(arena, io, &.{ "/usr/bin/xcrun", "--sdk", "macosx", "--show-sdk-path" });
        try installed.append(arena, try std.fs.path.join(arena, &.{ sdk, "SDKSettings.plist" }));
        var question = objects.Question.init("mir-adapter-installation");
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        std.mem.sort([]const u8, installed.items, {}, lessThan);
        for (installed.items) |file| {
            const stamp = objects.Stamp.of(io, file) orelse return error.InvalidAdapterToolchain;
            question.file(file, stamp);
            if (!stamp.settled(now)) hash.external(file, try hashFile(io, Dir.cwd(), file));
        }
        hash.toolchain(&question.final());
        return hash;
    }
};

fn query(arena: Allocator, io: std.Io, argv: []const []const u8) ![]const u8 {
    const child = try std.process.run(arena, io, .{ .argv = argv });
    if (child.term != .exited or child.term.exited != 0) return error.InvalidAdapterToolchain;
    return std.mem.trimEnd(u8, child.stdout, "\r\n");
}

pub fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
