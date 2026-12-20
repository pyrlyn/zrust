//! A private, typed C boundary for two opt-in sets of Rust predicates.
//! Only rustc links the dependency and calls its Rust ABI.
const std = @import("std");
const macho = @import("../jit/macho.zig");
const cloneFile = @import("../object_cache.zig").cloneFile;
const zrmir = @import("../zrmir.zig");
const target = @import("../cargo.zig").target;
const promote = @import("promote.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Slot = enum(u8) { parser = 0, lower = 1, upper = 2 };
pub const Artifact = struct {
    rlib: []const u8,
    rmeta: ?[]const u8,
    dirs: []const []const u8,
    symbol: []const u8,
    hash: [32]u8,
    metadata: bool,
};

const Entry = *const fn (u32) callconv(.c) u32;

pub const Library = struct {
    handle: *anyopaque,
    entries: [3]?Entry = @splat(null),

    pub fn open(arena: Allocator, io: std.Io, rustc: []const []const u8, artifact: ?Artifact, diag: *zrmir.Diagnostic) !Library {
        // A fresh path also prevents dyld from reusing a previous binding after an edit.
        var nonce: [16]u8 = undefined;
        try io.randomSecure(&nonce);
        const dir = try std.fmt.allocPrint(arena, "/tmp/zrust-mir-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
        try Dir.createDirAbsolute(io, dir, .fromMode(0o700));
        // Once loaded, dyld retains the image until close even after unlink.
        defer Dir.cwd().deleteTree(io, dir) catch |err| {
            std.debug.print("zrust-run-mir: cleanup {s}: {s}\n", .{ dir, @errorName(err) });
        };
        // The archive inspected after linking must be the same file rustc used,
        // even if another Cargo invocation replaces the original in the meantime.
        var snapshot = artifact;
        if (snapshot) |*dep| {
            dep.rlib = try copyArtifact(arena, io, dep.rlib, dir, "libparser.rlib");
            if (dep.rmeta) |meta| dep.rmeta = try copyArtifact(arena, io, meta, dir, "libparser.rmeta");
            const selected = if (dep.metadata) dep.rmeta.? else dep.rlib;
            const hash = try @import("../cargo_set.zig").hashFile(io, Dir.cwd(), selected);
            if (!std.mem.eql(u8, &hash, &dep.hash)) return error.StaleNativeArtifact;
        }
        const path = try build(arena, io, rustc, snapshot, dir, diag);
        const handle = std.c.dlopen(path, .{ .NOW = true, .LOCAL = true, .FIRST = true }) orelse
            return loaderError(arena, diag, path);
        var lib: Library = .{ .handle = handle };
        errdefer lib.close();
        inline for (.{ Slot.parser, Slot.lower, Slot.upper }) |slot| {
            if ((slot == .parser) == (artifact != null)) {
                const name = "zrust_mir_" ++ @tagName(slot);
                const address = std.c.dlsym(handle, name) orelse return loaderError(arena, diag, name);
                lib.entries[@backingInt(slot)] = @ptrCast(@alignCast(address));
            }
        }
        return lib;
    }

    pub fn close(self: *Library) void {
        _ = std.c.dlclose(self.handle);
        self.* = undefined;
    }

    pub fn call(self: *const Library, slot: Slot, x: i32) error{ InvalidChar, InvalidBool, UnboundNative }!i32 {
        const entry = self.entries[@backingInt(slot)] orelse return error.UnboundNative;
        if (!promote.validChar(x)) return error.InvalidChar;
        return switch (entry(@intCast(x))) {
            0 => 0,
            1 => 1,
            else => error.InvalidBool,
        };
    }
};

fn copyArtifact(arena: Allocator, io: std.Io, path: []const u8, dir: []const u8, name: []const u8) ![]const u8 {
    const cwd = Dir.cwd();
    const source = try cwd.realPathFileAlloc(io, path, arena);
    const dest = try std.fs.path.join(arena, &.{ dir, name });
    cloneFile(cwd, source, cwd, dest) catch try cwd.copyFile(source, cwd, dest, io, .{});
    const stat = try cwd.statFile(io, dest, .{});
    if (stat.kind != .file or stat.size == 0) return error.InvalidNativeArtifact;
    return dest;
}

fn loaderError(arena: Allocator, diag: *zrmir.Diagnostic, name: []const u8) error{ NativeLoadFailed, OutOfMemory } {
    const reason = if (std.c.dlerror()) |msg| std.mem.span(msg) else "unknown loader error";
    diag.message = try std.fmt.allocPrint(arena, "{s}: {s}", .{ name, reason });
    return error.NativeLoadFailed;
}

fn build(arena: Allocator, io: std.Io, rustc: []const []const u8, artifact: ?Artifact, dir: []const u8, diag: *zrmir.Diagnostic) ![:0]const u8 {
    const source = try std.fs.path.join(arena, &.{ dir, "adapter.rs" });
    const object = try std.fs.path.join(arena, &.{ dir, "adapter.o" });
    const image = try arena.printSentinel("{s}/adapter.dylib", .{dir}, 0);
    try Dir.cwd().writeFile(io, .{ .sub_path = source, .data = @embedFile("mir_adapter.rs") });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, rustc);
    try argv.appendSlice(arena, &.{
        "--crate-name=zrust_mir_adapter",
        "--crate-type=cdylib",
        "--target=" ++ target,
        "--edition=2024",
        "-Cpanic=abort",
        "-Ccodegen-units=1",
        "-Copt-level=0",
        try std.fmt.allocPrint(arena, "--emit=link={s},obj={s}", .{ image, object }),
        source,
    });
    if (artifact) |dep| {
        try argv.appendSlice(arena, &.{ "--cfg=zrust_parser", "-Zinline-mir=no" });
        // With both paths explicit, pinned rustc checks the full metadata's crate
        // hash against the archive, including when the latter contains a stub.
        try argv.append(arena, try std.fmt.allocPrint(arena, "--extern=parser={s}", .{dep.rlib}));
        if (dep.rmeta) |meta| try argv.append(arena, try std.fmt.allocPrint(arena, "--extern=parser={s}", .{meta}));
        for (dep.dirs) |path| try argv.append(arena, try std.fmt.allocPrint(arena, "-Ldependency={s}", .{path}));
    }
    const child = try std.process.run(arena, io, .{ .argv = argv.items });
    if (child.term != .exited or child.term.exited != 0) {
        diag.message = child.stderr;
        return error.NativeAdapterBuildFailed;
    }
    if (artifact) |dep| {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        verifyParser(scratch.allocator(), io, object, dep) catch |err| {
            diag.message = try std.fmt.allocPrint(arena, "expected {s} from {s}", .{ dep.symbol, dep.rlib });
            return err;
        };
    }
    return image;
}

// Requiring both ends of the same edge excludes an inlined copy, a similarly
// named function from a different crate and a metadata-only dependency.
fn verifyParser(arena: Allocator, io: std.Io, object: []const u8, dep: Artifact) !void {
    const expected = try std.mem.concat(arena, u8, &.{ "_", dep.symbol });
    const adapter = try macho.Object.parse(object, try Dir.cwd().readFileAlloc(io, object, arena, .unlimited));
    for (adapter.symbols) |symbol| {
        const bits = symbol.n_type.bits;
        if (bits.is_stab == 0 and bits.ext and bits.type == .undf and symbol.n_value == 0 and
            !symbol.n_desc.weak_ref and std.mem.eql(u8, adapter.symbolName(symbol), expected)) break;
    } else return error.MissingNativeReference;

    const archive = try macho.Archive.open(try Dir.cwd().readFileAlloc(io, dep.rlib, arena, .unlimited));
    const table = try archive.symbolTable(arena) orelse return error.MissingNativeSymbol;
    for (table) |definition| {
        if (!std.mem.eql(u8, definition.name, expected)) continue;
        const member = try archive.memberAt(definition.member);
        const code = try macho.Object.parse(member.name, member.bytes);
        for (code.symbols) |symbol| {
            const bits = symbol.n_type.bits;
            if (bits.is_stab == 0 and bits.ext and bits.type == .sect and
                std.mem.eql(u8, code.symbolName(symbol), expected)) return;
        }
    }
    return error.MissingNativeSymbol;
}
