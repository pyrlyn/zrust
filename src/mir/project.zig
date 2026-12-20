//! Evidence for skipping Cargo. A rustc dependency list alone misses
//! workspace discovery, config files and build scripts. Accept only a locked
//! workspace with an inspectable graph, otherwise let Cargo do its job.
const std = @import("std");
const Fence = @import("fence.zig").Fence;
const Memo = @import("digests.zig").Memo;
const cache = @import("../frontend_cache.zig");
const Stamp = @import("../object_cache.zig").Stamp;
const inputs = @import("inputs.zig");
const lessThan = @import("adapter_key.zig").lessThan;
const Bytes = []const u8;
const Dir = std.Io.Dir;
const Path = std.fs.path;
const eql = std.mem.eql;
const starts = std.mem.startsWith;
const ends = std.mem.endsWith;
const registry = "registry+https://github.com/rust-lang/crates.io-index#";
const libc = registry ++ "libc@0.2.191";
const crossbeam = registry ++ "crossbeam-utils@0.8.21";

// Retain only fields required for checking the graph and resolving the
// native artifact. In particular never persist build-script environment.
const Message = struct {
    reason: Bytes,
    package_id: Bytes = "",
    manifest_path: Bytes = "",
    target: struct { kind: []const Bytes = &.{}, name: Bytes = "", src_path: Bytes = "" } = .{},
    filenames: []const Bytes = &.{},
    linked_libs: []const Bytes = &.{},
    linked_paths: []const Bytes = &.{},
};

fn parse(init: std.process.Init, line: Bytes) !Message {
    return std.json.parseFromSliceLeaky(Message, init.arena.allocator(), line, .{ .ignore_unknown_fields = true });
}

pub fn artifacts(init: std.process.Init, messages: Bytes) !Bytes {
    const arena = init.arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    var kept: std.ArrayList(u8) = .empty;
    var finished = false;
    while (lines.next()) |line| {
        if (line[0] != '{') continue;
        const msg = try parse(init, line);
        if (eql(u8, msg.reason, "build-finished")) {
            finished = true;
        } else if (eql(u8, msg.reason, "build-script-executed")) {
            const links = try std.json.parseFromSliceLeaky(struct {
                linked_libs: []const Bytes,
                linked_paths: []const Bytes,
                env: []const std.json.Value,
            }, arena, line, .{ .ignore_unknown_fields = true });
            if ((!eql(u8, msg.package_id, libc) and !eql(u8, msg.package_id, crossbeam)) or
                links.linked_libs.len != 0 or links.linked_paths.len != 0 or links.env.len != 0) return error.UntrackedBuildScript;
        } else if (!eql(u8, msg.reason, "compiler-artifact")) continue;
        try kept.appendSlice(arena, try std.json.Stringify.valueAlloc(arena, msg, .{}));
        try kept.append(arena, '\n');
    }
    if (!finished) return error.IncompleteGraph;
    return kept.items;
}

fn scriptFile(init: std.process.Init, dir: Bytes, name: Bytes, expected: Bytes, fence: ?*Fence) !void {
    const arena = init.arena.allocator();
    const file = try Path.join(arena, &.{ dir, name });
    Fence.watch(fence, file);
    _ = Stamp.of(init.io, file) orelse return error.UntrackedBuildScript;
    const data = try Dir.cwd().readFileAlloc(init.io, file, arena, .limited(128 * 1024));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    if (!eql(u8, &std.fmt.bytesToHex(digest, .lower), expected)) return error.UntrackedBuildScript;
}

// These two registry scripts use Cargo cfg, inherited variables and the
// compiler version. A local package with the same name has no such contract.
fn script(init: std.process.Init, msg: Message, fence: ?*Fence) !void {
    const dir = Path.dirname(msg.manifest_path) orelse return error.UntrackedBuildScript;
    if (!eql(u8, msg.target.src_path, try Path.join(init.arena.allocator(), &.{ dir, "build.rs" }))) return error.UntrackedBuildScript;
    if (eql(u8, msg.package_id, crossbeam)) {
        try scriptFile(init, dir, "build.rs", "7a7f9e56ea7fb4f78c4e532b84b9d27be719d600e85eaeb3a2f4b79a4f0b419c", fence);
        try scriptFile(init, dir, "build-common.rs", "502cb7494549bed6fa10ac7bea36e880eeb60290dc69b679ac5c92b376469562", fence);
        try scriptFile(init, dir, "no_atomic.rs", "fc1baa4489d9842988bacaaa545a7d7d0e2f8b93cfa0b7d1ae31f21256e4cb0a", fence);
    } else if (eql(u8, msg.package_id, libc)) {
        try scriptFile(init, dir, "build.rs", "e70593206df4d2a3138eab463567e0ae8f91c1bea565da4ab5370ea8986840ac", fence);
    } else return error.UntrackedBuildScript;
}

fn config(init: std.process.Init, hash: *cache.Hasher, dir: Bytes, started: ?i96, fence: ?*Fence) !void {
    const arena = init.arena.allocator();
    for ([_]Bytes{ "config", "config.toml" }) |base| {
        const path = try Path.join(arena, &.{ dir, base });
        const st = Dir.cwd().statFile(init.io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                Fence.missing(fence, path, .NOENT);
                continue;
            },
            else => return err,
        };
        Fence.watch(fence, path);
        const current = if (fence != null) try Dir.cwd().statFile(init.io, path, .{}) else st;
        if (current.kind != .file or (started != null and current.ctime.nanoseconds >= started.?)) return error.UntrackedConfig;
        const data = try Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1024 * 1024));
        // Do not try to interpret Cargo's config includes or source overrides.
        for ([_]Bytes{ "include", "paths", "source", "patch", "\\u", "\\U" }) |key| {
            if (std.mem.indexOf(u8, data, key) != null) return error.UntrackedConfig;
        }
        hash.source(path, cache.contentsHash(data));
    }
}

fn regular(init: std.process.Init, hash: *cache.Hasher, path: Bytes, started: ?i96, memo: ?*Memo, fence: ?*Fence) !void {
    Fence.watch(fence, path);
    const stamp = Stamp.of(init.io, path) orelse return error.UntrackedInput;
    if (started) |ns| if (stamp.ctime_ns >= ns) return error.ChangedInputs;
    hash.source(path, try Memo.digest(memo, init.io, path, stamp));
}

fn workspace(init: std.process.Init, hash: *cache.Hasher, root: Bytes, started: ?i96, fence: ?*Fence) !void {
    const arena = init.arena.allocator();
    var parent: ?Bytes = try std.process.currentPathAlloc(init.io, arena);
    while (parent) |dir| : (parent = Path.dirname(dir)) {
        try config(init, hash, try Path.join(arena, &.{ dir, ".cargo" }), started, fence);
    }
    parent = Path.dirname(root);
    while (parent) |dir| : (parent = Path.dirname(dir)) {
        const manifest = try Path.join(arena, &.{ dir, "Cargo.toml" });
        Dir.cwd().access(init.io, manifest, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                Fence.missing(fence, manifest, .NOENT);
                continue;
            },
            else => return err,
        };
        try regular(init, hash, manifest, started, null, fence);
    }
    const home = init.environ_map.get("CARGO_HOME") orelse try Path.join(arena, &.{ init.environ_map.get("HOME") orelse return error.UntrackedConfig, ".cargo" });
    try config(init, hash, home, started, fence);
    try regular(init, hash, try Path.join(arena, &.{ root, "Cargo.lock" }), started, null, fence);

    // New workspace members, auto-discovered targets and build.rs can
    // change Cargo's command without changing a previously compiled file.
    Fence.watch(fence, root);
    const dir = try Dir.cwd().openDir(init.io, root, .{ .iterate = true });
    defer dir.close(init.io);
    var walk = try dir.walkSelectively(arena);
    defer walk.deinit();
    var paths: std.ArrayList(Bytes) = .empty;
    while (try walk.next(init.io)) |entry| {
        if (paths.items.len >= 100000) return error.UntrackedInput;
        if (entry.kind == .directory) {
            if (eql(u8, entry.basename, ".git") or eql(u8, entry.path, "target/zrust-mir")) continue;
            try paths.append(arena, try std.mem.concat(arena, u8, &.{ entry.path, "/" }));
            if (fence != null) Fence.watch(fence, try Path.join(arena, &.{ root, entry.path }));
            try walk.enter(init.io, entry);
            continue;
        }
        if (entry.kind == .sym_link and fence != null) Fence.watch(fence, try Path.join(arena, &.{ root, entry.path }));
        if (entry.kind == .sym_link and (try entry.dir.statFile(init.io, entry.basename, .{})).kind == .directory) return error.UntrackedInput;
        if (!std.ascii.eqlIgnoreCase(entry.basename, "Cargo.toml") and !std.ascii.endsWithIgnoreCase(entry.basename, ".rs")) continue;
        if (entry.kind != .file) return error.UntrackedInput;
        try paths.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort(Bytes, paths.items, {}, lessThan);
    for (paths.items) |path| {
        if (!ends(u8, path, "/") and (std.ascii.eqlIgnoreCase(Path.basename(path), "Cargo.toml") or std.ascii.eqlIgnoreCase(Path.basename(path), "build.rs"))) {
            try regular(init, hash, try Path.join(arena, &.{ root, path }), started, null, fence);
        } else hash.flag(path);
    }
}

const Dependency = @import("dependency.zig").Record;
const Edge = @import("checked.zig").Edge;

fn mentions(edge: Edge, dep: *const Dependency) bool {
    for (edge.files) |file| {
        if (std.ascii.eqlIgnoreCase(Path.stem(file), Path.stem(dep.metadata))) return true;
    }
    return false;
}

fn byMetadata(_: void, a: Dependency, b: Dependency) bool {
    return lessThan({}, a.metadata, b.metadata);
}

// Cargo's order depends on scheduling. Always hash and replay the leaf
// first, then independent direct consumers in a stable order.
pub fn captureUpstream(init: std.process.Init, root: Bytes, rustc: Bytes, parser: *const Dependency, leaf: Dependency, edges: []const Edge, shared: bool) ![]Dependency {
    const arena = init.arena.allocator();
    const direct = try leaf.referencedBy(parser.recipe);
    var list: std.ArrayList(Dependency) = .empty;
    try list.append(arena, leaf);
    // Reject conflicting receipts before filtering by the selected edge.
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try seen.put(arena, parser.command.dep_info, {});
    try seen.put(arena, leaf.command.dep_info, {});
    for (edges) |edge| {
        if ((try seen.getOrPut(arena, edge.dep_info)).found_existing) return error.UnprovenChain;
        if (!mentions(edge, &leaf)) continue;
        if (!shared) return error.UnprovenChain;
        const recipe = edge.recipe orelse return error.UnprovenChain;
        if (!try leaf.referencedBy(recipe)) return error.UnprovenChain;
        const consumer = try Dependency.capture(init, root, rustc, recipe, edge.name, parser.recipe, leaf.seed);
        if (!eql(u8, edge.dep_info, consumer.command.dep_info) or edge.files.len != consumer.command.files.len) return error.UnprovenChain;
        for (edge.files, consumer.command.files) |a, b| if (!eql(u8, a, b)) return error.UnprovenChain;
        for (list.items[1..]) |other| {
            if (eql(u8, other.name, consumer.name) or try other.referencedBy(recipe) or
                try consumer.referencedBy(other.recipe)) return error.UnprovenChain;
        }
        try list.append(arena, consumer);
    }
    if (!direct and list.items.len < 3) return error.UnprovenChain;
    std.mem.sort(Dependency, list.items[1..], {}, byMetadata);
    return list.items;
}

// A fresh Cargo artifact without a receipt cannot prove that it is
// independent of every rebuilt library.
fn checkConsumer(edges: []const Edge, info: Bytes, upstream: []const Dependency) !void {
    for (edges) |edge| {
        if (!eql(u8, info, edge.dep_info)) continue;
        for (upstream) |*dep| if (mentions(edge, dep)) return error.UnprovenChain;
        return;
    }
    return error.UnprovenChain;
}

pub const Chain = struct {
    fence: ?*Fence = null,
    memo: ?*Memo = null,
    parser: ?*const Dependency,
    upstream: []const Dependency,
    seed_edges: ?[]const Edge = null,
};

pub fn fingerprint(init: std.process.Init, root: Bytes, messages: Bytes, command: inputs.Command, started: ?i96, chain: Chain) !cache.Fingerprint {
    const arena = init.arena.allocator();
    var hash = cache.Hasher.init();
    try workspace(init, &hash, root, started, chain.fence);
    var scripts: std.StringHashMapUnmanaged(void) = .empty;
    var compiled: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    var selected = false;
    const replaced = try arena.alloc(bool, 1 + chain.upstream.len);
    @memset(replaced, false);
    const parser = chain.parser;
    // Only a direct rebuild requires pre-existing artifacts throughout
    // the run. On a Cargo seed they can still be under construction.
    const stable_since = if (parser != null and parser.?.generation != null) started else null;
    const local = try std.mem.concat(arena, u8, &.{ root, "/" });
    while (lines.next()) |line| {
        const msg = try parse(init, line);
        if (eql(u8, msg.reason, "build-finished")) continue;
        if (eql(u8, msg.reason, "build-script-executed")) {
            try scripts.put(arena, msg.package_id, {});
            continue;
        }
        if (msg.target.kind.len != 1) return error.UntrackedInput;
        const kind = msg.target.kind[0];
        const external = starts(u8, msg.package_id, registry);
        if (external) {
            try regular(init, &hash, msg.manifest_path, started, null, chain.fence);
        } else {
            // Cargo preserves the spelling of an absolute --manifest-path.
            // macOS temporary checkouts commonly have both /var and /private/var names.
            const manifest_path = try Dir.cwd().realPathFileAlloc(init.io, msg.manifest_path, arena);
            if (chain.fence) |f| if (!eql(u8, manifest_path, msg.manifest_path)) f.close();
            if (!starts(u8, msg.package_id, "path+") or !starts(u8, manifest_path, local)) return error.UntrackedInput;
        }
        if (eql(u8, kind, "custom-build")) {
            try script(init, msg, chain.fence);
            try compiled.put(arena, msg.package_id, {});
            continue;
        }
        if (!eql(u8, kind, "lib") and !eql(u8, kind, "rlib")) return error.UntrackedInput;
        const src = if (external) msg.target.src_path else blk: {
            const path = try Dir.cwd().realPathFileAlloc(init.io, msg.target.src_path, arena);
            if (chain.fence) |f| if (!eql(u8, path, msg.target.src_path)) f.close();
            if (!starts(u8, path, local)) return error.UntrackedInput;
            break :blk path[local.len..];
        };
        if (eql(u8, src, command.root)) {
            if (selected) return error.UntrackedInput;
            selected = true;
            continue;
        }
        var dep: ?Bytes = null;
        for (msg.filenames) |file| {
            if (!ends(u8, file, ".rmeta") and !ends(u8, file, ".rlib")) return error.UntrackedInput;
            try regular(init, &hash, file, stable_since, chain.memo, chain.fence);
            if (ends(u8, file, ".rlib")) {
                const stem = Path.stem(file);
                if (!starts(u8, stem, "lib")) return error.UntrackedInput;
                dep = try std.fmt.allocPrint(arena, "{s}/{s}.d", .{ Path.dirname(file) orelse return error.UntrackedInput, stem[3..] });
            }
        }
        const info = dep orelse return error.UntrackedInput;
        Fence.watch(chain.fence, info);
        const manifest = try inputs.readManifest(init, info, src);
        // Keep the original Cargo evidence in the graph even when
        // a private generation has a newer source manifest.
        for (0..replaced.len) |i| {
            const p = if (i == 0) parser orelse continue else &chain.upstream[i - 1];
            if (!eql(u8, p.command.dep_info, info)) {
                if (chain.upstream.len != 0 and eql(u8, msg.target.name, p.name)) return error.UnprovenChain;
                continue;
            }
            if (replaced[i] or external or !eql(u8, msg.target.name, p.name) or !eql(u8, src, p.command.root) or
                msg.filenames.len != 2 or !((eql(u8, msg.filenames[0], p.archive) and eql(u8, msg.filenames[1], p.metadata)) or
                (eql(u8, msg.filenames[1], p.archive) and eql(u8, msg.filenames[0], p.metadata)))) return error.InvalidNativeArtifact;
            if (p.generation == null and !eql(u8, manifest, p.manifest)) return error.ChangedInputs;
            // Only parser and the selected leaf may have an edit pending.
            if ((started != null or i >= 2) and !try inputs.currentAt(init, p.manifest, started, root)) return error.ChangedInputs;
            replaced[i] = true;
            break;
        } else {
            if (chain.upstream.len != 0) {
                if (chain.seed_edges) |edges| try checkConsumer(edges, info, chain.upstream);
            }
            if (try inputs.observeGuarded(init, manifest, started, root, false, chain.fence) == null) return error.ChangedInputs;
        }
        hash.source(src, cache.contentsHash(manifest));
    }
    var it = scripts.keyIterator();
    while (it.next()) |name| if (!compiled.contains(name.*)) return error.UntrackedBuildScript;
    if (!selected or (parser != null and !replaced[0])) return error.UntrackedInput;
    for (replaced[1..]) |seen| if (!seen) return error.UnprovenChain;
    return hash.final();
}
