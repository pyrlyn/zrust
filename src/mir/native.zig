//! A private, typed C boundary for two opt-in sets of Rust predicates.
//! Only rustc links the dependency and calls its Rust ABI.
const std = @import("std");
const macho = @import("../jit/macho.zig");
const cloneFile = @import("../object_cache.zig").cloneFile;
const zrmir = @import("../zrmir.zig");
const target = @import("../cargo.zig").target;
const promote = @import("promote.zig");
const keying = @import("adapter_key.zig");
pub const Cache = keying.Cache;
const Store = @import("adapter_store.zig").Store;
const Fingerprint = @import("../frontend_cache.zig").Fingerprint;
const hashFile = @import("../cargo_set.zig").hashFile;
const Timestamp = std.Io.Timestamp;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

pub const Slot = enum(u8) { parser = 0, lower = 1, upper = 2 };
pub const Artifact = struct {
    rlib: []const u8,
    rmeta: ?[]const u8,
    dirs: []const []const u8,
    inputs: [][]const u8 = &.{},
    symbol: []const u8,
    hash: [32]u8,
    metadata: bool,
    replacement: ?@import("dependency.zig").Binding = null,
};

const Stats = struct {
    key: ?Fingerprint = null,
    hit: bool = false,
    stored: bool = false,
    lookup_ns: i96 = 0,
    store_ns: i96 = 0,
    build_ns: i96 = 0,
};

const Entry = *const fn (u32) callconv(.c) u32;

const Pending = struct {
    path: []const u8,
    object: []const u8,
    image: []const u8,

    fn read(arena: Allocator, io: std.Io, path: []const u8, object: []const u8, image: []const u8) !Pending {
        const limit = @import("adapter_store.zig").limit;
        return .{
            .path = path,
            .object = try Dir.cwd().readFileAlloc(io, object, arena, .limited(limit)),
            .image = try Dir.cwd().readFileAlloc(io, image, arena, .limited(limit)),
        };
    }
};

pub const Library = struct {
    pending: ?Pending = null,
    handle: *anyopaque,
    stats: Stats,
    entries: [3]?Entry = @splat(null),

    pub fn open(arena: Allocator, io: std.Io, rustc: []const []const u8, artifact: ?Artifact, cache: ?Cache, diag: *zrmir.Diagnostic) !Library {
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
            if (dep.replacement) |pair| {
                if (!dep.metadata or dep.rmeta == null) return error.InvalidNativeArtifact;
                dep.rlib = try std.fs.path.join(arena, &.{ dir, "libparser.rlib" });
                dep.rmeta = try std.fs.path.join(arena, &.{ dir, "libparser.rmeta" });
                const materialize = @import("adapter_store.zig").materialize;
                try materialize(io, dep.rlib, pair.archive, 0o600);
                try materialize(io, dep.rmeta.?, pair.metadata, 0o600);
            } else {
                dep.rlib = try copyArtifact(arena, io, dep.rlib, dir, "libparser.rlib");
                if (dep.rmeta) |meta| dep.rmeta = try copyArtifact(arena, io, meta, dir, "libparser.rmeta");
            }
            const selected = if (dep.metadata) dep.rmeta.? else dep.rlib;
            const hash = try hashFile(io, Dir.cwd(), selected);
            if (!std.mem.eql(u8, &hash, &dep.hash)) return error.StaleNativeArtifact;
        }
        const object = try std.fs.path.join(arena, &.{ dir, "adapter.o" });
        const image = try arena.printSentinel("{s}/adapter.dylib", .{dir}, 0);
        var stats: Stats = .{};
        var store: ?Store = null;
        defer if (store) |s| s.close(io);
        var key: Fingerprint = undefined;
        if (cache) |config| {
            const start = Timestamp.now(io, .awake);
            store = try Store.open(io, config.path);
            key = try cacheKey(arena, io, config, rustc, &snapshot, artifact, dir);
            stats.key = key;
            if (config.required_key) |expected| {
                if (!std.mem.eql(u8, &expected, &key)) return error.ChangedAdapter;
            }
            stats.hit = try store.?.fetch(arena, io, key, object, image);
            if (!stats.hit and config.required_key != null) return error.ChangedAdapter;
            stats.lookup_ns = start.durationTo(.now(io, .awake)).toNanoseconds();
        }
        if (!stats.hit) {
            const start = Timestamp.now(io, .awake);
            try build(arena, io, rustc, snapshot, dir, object, image, cache != null, diag);
            stats.build_ns = start.durationTo(.now(io, .awake)).toNanoseconds();
        }
        // Recheck the symbol edge against the current archive even on a hit.
        if (snapshot) |dep| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            verifyParser(scratch.allocator(), io, object, dep) catch |err| {
                diag.message = try std.fmt.allocPrint(arena, "expected {s} from {s}", .{ dep.symbol, dep.rlib });
                return err;
            };
        }
        if (cache != null) try checkLibraries(arena, io, image);
        const handle = std.c.dlopen(image, .{ .NOW = true, .LOCAL = true, .FIRST = true }) orelse
            return loaderError(arena, diag, image);
        var lib: Library = .{ .handle = handle, .stats = stats };
        errdefer lib.close();
        inline for (.{ Slot.parser, Slot.lower, Slot.upper }) |slot| {
            if ((slot == .parser) == (artifact != null)) {
                const name = "zrust_mir_" ++ @tagName(slot);
                const address = std.c.dlsym(handle, name) orelse return loaderError(arena, diag, name);
                lib.entries[@backingInt(slot)] = @ptrCast(@alignCast(address));
            }
        }
        if (store) |s| {
            if (!stats.hit) {
                const start = Timestamp.now(io, .awake);
                // A dependency edit must defer publication until the caller and inputs pass validation.
                // An ordinary cache miss can still run the loaded library if caching fails.
                const deferred = artifact != null and artifact.?.replacement != null;
                lib.cacheBuilt(arena, io, if (deferred) null else s, cache.?.path, object, image) catch |err| {
                    if (deferred) return err;
                    std.debug.print("zrust-run-mir: adapter cache not updated: {s}\n", .{@errorName(err)});
                };
                lib.stats.store_ns = start.durationTo(.now(io, .awake)).toNanoseconds();
            }
        }
        return lib;
    }

    fn cacheBuilt(self: *Library, arena: Allocator, io: std.Io, store: ?Store, path: []const u8, object: []const u8, image: []const u8) !void {
        const pending = try Pending.read(arena, io, path, object, image);
        if (store) |s| {
            try s.write(io, .adapter, self.stats.key.?, pending.object, pending.image);
            self.stats.stored = true;
        } else {
            self.pending = pending;
        }
    }

    pub fn publishPending(self: *Library, io: std.Io) !void {
        const pending = self.pending orelse return;
        const start = Timestamp.now(io, .awake);
        const store = try Store.open(io, pending.path);
        defer store.close(io);
        try store.write(io, .adapter, self.stats.key.?, pending.object, pending.image);
        self.pending = null;
        self.stats.stored = true;
        self.stats.store_ns += start.durationTo(.now(io, .awake)).toNanoseconds();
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

const flags = [_][]const u8{
    "--crate-name=zrust_mir_adapter",
    "--crate-type=cdylib",
    "--target=" ++ target,
    "--edition=2024",
    "-Cpanic=abort",
    "-Ccodegen-units=1",
    "-Copt-level=0",
};
const cache_linker = "-Clinker=/usr/bin/cc";
const parser_flags = [_][]const u8{ "--cfg=zrust_parser", "-Zinline-mir=no" };
const source_bytes = @embedFile("mir_adapter.rs");

fn cacheKey(arena: Allocator, io: std.Io, config: Cache, rustc: []const []const u8, snapshot: *?Artifact, original: ?Artifact, dir: []const u8) !Fingerprint {
    var hash = try config.identity(arena, io, rustc);
    hash.source("mir_adapter.rs", @import("../frontend_cache.zig").contentsHash(source_bytes));
    for (flags) |arg| hash.flag(arg);
    hash.flag(cache_linker);
    if (snapshot.*) |*dep| {
        for (parser_flags) |arg| hash.flag(arg);
        hash.codegen(dep.symbol);
        if (dep.replacement) |pair| hash.external("checked parser", pair.key);
        const selected = original.?;
        hash.external(selected.rlib, try hashFile(io, Dir.cwd(), dep.rlib));
        if (dep.rmeta) |meta| hash.external(selected.rmeta.?, try hashFile(io, Dir.cwd(), meta));

        // Cargo messages arrive in completion order. Freeze the complete library
        // search set and give rustc only copies whose bytes went into the key.
        const deps = try std.fs.path.join(arena, &.{ dir, "deps" });
        try Dir.createDirAbsolute(io, deps, .fromMode(0o700));
        std.mem.sort([]const u8, dep.inputs, {}, keying.lessThan);
        var names: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (dep.inputs) |input| {
            if (std.mem.eql(u8, input, selected.rlib) or
                (selected.rmeta != null and std.mem.eql(u8, input, selected.rmeta.?))) continue;
            const name = std.fs.path.basename(input);
            if ((try names.getOrPut(arena, name)).found_existing) return error.AmbiguousNativeArtifact;
            const path = try copyArtifact(arena, io, input, deps, name);
            hash.external(input, try hashFile(io, Dir.cwd(), path));
        }
        const dirs = try arena.alloc([]const u8, 1);
        dirs[0] = deps;
        dep.dirs = dirs;
    }
    return hash.final();
}

// A cached image may depend on the platform but not on a mutable
// project dylib outside the snapshot.
fn checkLibraries(arena: Allocator, io: std.Io, path: []const u8) !void {
    const bytes = try Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024));
    defer arena.free(bytes);
    const commands = (try @import("../codegen/macho_dylib.zig").read(arena, bytes)) orelse return error.InvalidAdapterImage;
    for (commands.libraries) |name| {
        if (!std.mem.startsWith(u8, name, "/usr/lib/") and !std.mem.startsWith(u8, name, "/System/Library/"))
            return error.UntrackedNativeLink;
    }
}

fn build(arena: Allocator, io: std.Io, rustc: []const []const u8, artifact: ?Artifact, dir: []const u8, object: []const u8, image: []const u8, cached: bool, diag: *zrmir.Diagnostic) !void {
    const source = try std.fs.path.join(arena, &.{ dir, "adapter.rs" });
    try Dir.cwd().writeFile(io, .{ .sub_path = source, .data = source_bytes });
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, rustc);
    try argv.appendSlice(arena, &flags);
    if (cached) try argv.append(arena, cache_linker);
    try argv.appendSlice(arena, &.{
        try std.fmt.allocPrint(arena, "--emit=link={s},obj={s}", .{ image, object }),
        source,
    });
    if (artifact) |dep| {
        try argv.appendSlice(arena, &parser_flags);
        // With both paths explicit, pinned rustc checks the full metadata's crate
        // hash against the archive, including when the latter contains a stub.
        try argv.append(arena, try std.fmt.allocPrint(arena, "--extern=parser={s}", .{dep.rlib}));
        if (dep.rmeta) |meta| try argv.append(arena, try std.fmt.allocPrint(arena, "--extern=parser={s}", .{meta}));
        for (dep.dirs) |path| try argv.append(arena, try std.fmt.allocPrint(arena, "-Ldependency={s}", .{path}));
    }
    // rustc also writes temporary rcgu objects in its working directory.
    // Two writers of the same key must never share those intermediate paths.
    const child = try std.process.run(arena, io, .{ .argv = argv.items, .cwd = .{ .path = dir } });
    if (child.term != .exited or child.term.exited != 0) {
        diag.message = child.stderr;
        return error.NativeAdapterBuildFailed;
    }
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
