//! A verified path from the caller through parser to one optional
//! workspace dependency. Cargo's original artifacts remain immutable.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const inputs = @import("inputs.zig");
const recheck = @import("recheck.zig");
const storage = @import("adapter_store.zig");
const Bytes = []const u8;
const Fingerprint = cache.Fingerprint;
const Path = std.fs.path;
const eql = std.mem.eql;
const Env = std.process.Environ.Map;

pub const Binding = struct {
    name: Bytes,
    logical: Bytes,
    rlib: Bytes,
    leaf: ?*const Binding,
    emitted: Bytes,
    key: Fingerprint,
    archive: Bytes,
    metadata: Bytes,

    pub fn publish(self: Binding, io: std.Io, store: storage.Store) !void {
        try store.write(io, .dependency, self.key, self.archive, self.metadata);
    }
};

const Generation = struct {
    key: Fingerprint,
    // Compare this exact name with the shim's receipt. It is never opened.
    emitted: Bytes,
};

pub const Record = struct {
    name: Bytes,
    recipe: recheck.Recipe,
    command: inputs.Command,
    deps: Fingerprint,
    manifest: Bytes,
    metadata: Bytes,
    archive: Bytes,
    seed: Fingerprint,
    generation: ?Generation = null,

    pub fn capture(init: std.process.Init, root: Bytes, rustc: Bytes, recipe: recheck.Recipe, name: Bytes, consumer: recheck.Recipe, seed: Fingerprint) !Record {
        const arena = init.arena.allocator();
        const command = try inputs.Command.parse(arena, recipe.argv);
        try recipe.validate(init, rustc, root, .{ .dependency = name }, command);
        if (Path.isAbsolute(command.root)) return error.UntrackedInput;
        for ([_][]const Bytes{ command.files, command.dirs }) |paths| {
            for (paths) |path| if (!Path.isAbsolute(path)) return error.UntrackedInput;
        }
        const dir = Path.dirname(command.dep_info) orelse return error.ChangedCommand;
        const stem = Path.stem(command.dep_info);
        const meta = try std.fmt.allocPrint(arena, "{s}/lib{s}.rmeta", .{ dir, stem });
        _ = try externIndex(consumer.argv, name, meta);
        return .{
            .name = name,
            .recipe = recipe,
            .command = command,
            .deps = try command.dependencies(arena, init.io),
            .manifest = try command.manifest(init),
            .metadata = meta,
            .archive = try std.fmt.allocPrint(arena, "{s}/lib{s}.rlib", .{ dir, stem }),
            .seed = seed,
        };
    }

    pub fn verify(self: Record, init: std.process.Init, root: Bytes, rustc: Bytes, started: ?i96) !void {
        try self.recipe.validate(init, rustc, root, .{ .dependency = self.name }, self.command);
        const deps = try self.command.dependenciesSince(init.arena.allocator(), init.io, started);
        if (!eql(u8, &self.deps, &deps)) return error.ChangedInputs;
    }

    fn binding(self: Record, archive: Bytes, metadata: Bytes, emitted: Bytes, leaf: ?*const Binding) Binding {
        var hash = cache.Hasher.init();
        hash.codegen("zrust-mir-dependency-1");
        hash.external("caller", self.seed);
        for (self.recipe.argv) |arg| hash.flag(arg);
        hash.external("environment", self.recipe.env);
        if (leaf) |l| hash.external("transitive", l.key);
        hash.source(self.command.root, cache.contentsHash(self.manifest));
        hash.external(self.archive, cache.contentsHash(archive));
        hash.external(self.metadata, cache.contentsHash(metadata));
        return .{ .key = hash.final(), .name = self.name, .logical = self.metadata, .rlib = self.archive, .leaf = leaf, .emitted = emitted, .archive = archive, .metadata = metadata };
    }

    pub fn load(self: Record, init: std.process.Init, store: storage.Store, leaf: ?*const Binding) !?Binding {
        const gen = self.generation orelse return null;
        const pair = try store.read(init.arena.allocator(), init.io, .dependency, gen.key) orelse return error.MissingNativeArtifact;
        const result = self.binding(pair.bytes[0..pair.split], pair.bytes[pair.split..], gen.emitted, leaf);
        if (!eql(u8, &gen.key, &result.key)) return error.ChangedInputs;
        return result;
    }

    pub fn compile(self: *Record, init: std.process.Init, env: *const Env, rustc: Bytes, leaf: ?*const Binding) !Binding {
        const dir = try recheck.scratch(init);
        defer recheck.cleanup(init.io, dir);
        var recipe = self.recipe;
        if (leaf) |l| {
            const deps = try self.redirect(init, &recipe, dir, l, self.deps);
            const path = try Path.join(init.arena.allocator(), &.{ deps, Path.basename(l.logical) });
            try redirectExtern(init, &recipe, l, path);
        } else if (!eql(u8, self.name, "parser")) {
            _ = try self.redirect(init, &recipe, dir, null, self.deps);
        }
        _ = try recipe.runIn(init, env, rustc, self.manifest, dir);
        const arena = init.arena.allocator();
        const archive = try Path.join(arena, &.{ dir, Path.basename(self.archive) });
        const meta = try Path.join(arena, &.{ dir, Path.basename(self.metadata) });
        const cwd = std.Io.Dir.cwd();
        const result = self.binding(try cwd.readFileAlloc(init.io, archive, arena, .limited(storage.limit)), try cwd.readFileAlloc(init.io, meta, arena, .limited(storage.limit)), "", leaf);
        self.generation = .{ .key = result.key, .emitted = "" };
        return result;
    }

    // The root needs metadata only. Give it the exact bytes that will be
    // paired with the archive for the native binding, even on later root edits.
    pub fn recheckCaller(self: *Record, init: std.process.Init, env: *const Env, rustc: Bytes, root: recheck.Recipe, root_deps: Fingerprint, expected: Bytes, dep: *Binding) !Bytes {
        const arena = init.arena.allocator();
        const dir = try recheck.scratch(init);
        defer recheck.cleanup(init.io, dir);
        dep.emitted = try Path.join(arena, &.{ dir, Path.basename(self.metadata) });
        try storage.materialize(init.io, dep.emitted, dep.metadata, 0o600);
        var rerun = root;
        if (dep.leaf) |leaf| _ = try self.redirect(init, &rerun, dir, leaf, root_deps);
        try redirectExtern(init, &rerun, dep, dep.emitted);
        self.generation = .{ .key = dep.key, .emitted = dep.emitted };
        return rerun.runIn(init, env, rustc, expected, dir);
    }

    fn redirect(self: Record, init: std.process.Init, recipe: *recheck.Recipe, dir: Bytes, leaf: ?*const Binding, expected: Fingerprint) !Bytes {
        const arena = init.arena.allocator();
        const cmd = try inputs.Command.parse(arena, recipe.argv);
        const paths = try cmd.verifiedSearch(arena, init.io, expected);
        const deps = try @import("search.zig").freeze(arena, init.io, dir, paths, .{ .rlib = self.archive, .rmeta = self.metadata }, leaf, null);
        const argv = try arena.dupe(Bytes, recipe.argv);
        const search = try std.mem.concat(arena, u8, &.{ "dependency=", deps });
        var replaced: usize = 0;
        for (argv[1..], 1..) |*arg, i| {
            if (!eql(u8, argv[i - 1], "-L")) continue;
            arg.* = search;
            replaced += 1;
        }
        if (replaced == 0 or replaced != cmd.dirs.len) return error.ChangedCommand;
        recipe.argv = argv;
        return deps;
    }
};

// A path match alone could authorize a renamed or duplicate edge.
fn externIndex(argv: []const Bytes, name: Bytes, metadata: Bytes) !usize {
    var found: ?usize = null;
    for (argv[1..], 1..) |arg, i| {
        if (!eql(u8, argv[i - 1], "--extern")) continue;
        const path = @import("../rustc_args.zig").namedValue(arg, name) orelse {
            if (eql(u8, name, "parser") or std.mem.endsWith(u8, arg, metadata)) return error.ChangedCommand;
            continue;
        };
        if (found != null or !eql(u8, path, metadata)) return error.ChangedCommand;
        found = i;
    }
    return found orelse error.ChangedCommand;
}

fn redirectExtern(init: std.process.Init, recipe: *recheck.Recipe, dep: *const Binding, path: Bytes) !void {
    const arena = init.arena.allocator();
    const argv = try arena.dupe(Bytes, recipe.argv);
    const i = try externIndex(argv, dep.name, dep.logical);
    argv[i] = try std.mem.concat(arena, u8, &.{ dep.name, "=", path });
    recipe.argv = argv;
}
