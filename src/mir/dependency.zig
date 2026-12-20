//! Rebuild just the caller's sole direct dependency. Keep Cargo's original
//! graph as an immutable baseline. Only one verified parser artifact can be
//! replaced, so no other direct crate can retain the old dependency.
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
    logical: Bytes,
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
    recipe: recheck.Recipe,
    command: inputs.Command,
    deps: Fingerprint,
    manifest: Bytes,
    metadata: Bytes,
    archive: Bytes,
    seed: Fingerprint,
    generation: ?Generation = null,

    pub fn capture(init: std.process.Init, root: Bytes, rustc: Bytes, recipe: recheck.Recipe, caller: inputs.Command, seed: Fingerprint) !Record {
        const arena = init.arena.allocator();
        const command = try inputs.Command.parse(arena, recipe.argv);
        try recipe.validate(init, rustc, root, null, command);
        for ([_][]const Bytes{ command.files, command.dirs }) |paths| {
            for (paths) |path| if (!Path.isAbsolute(path)) return error.UntrackedInput;
        }
        const dir = Path.dirname(command.dep_info) orelse return error.ChangedCommand;
        const name = Path.stem(command.dep_info);
        const meta = try std.fmt.allocPrint(arena, "{s}/lib{s}.rmeta", .{ dir, name });
        if (caller.files.len != 1 or !eql(u8, caller.files[0], meta)) return error.UntrackedInput;
        return .{
            .recipe = recipe,
            .command = command,
            .deps = try command.dependencies(arena, init.io),
            .manifest = try command.manifest(init),
            .metadata = meta,
            .archive = try std.fmt.allocPrint(arena, "{s}/lib{s}.rlib", .{ dir, name }),
            .seed = seed,
        };
    }

    pub fn verify(self: Record, init: std.process.Init, root: Bytes, rustc: Bytes, started: ?i96) !void {
        try self.recipe.validate(init, rustc, root, null, self.command);
        const deps = try self.command.dependenciesSince(init.arena.allocator(), init.io, started);
        if (!eql(u8, &self.deps, &deps)) return error.ChangedInputs;
    }

    fn binding(self: Record, archive: Bytes, metadata: Bytes, emitted: Bytes) Binding {
        var hash = cache.Hasher.init();
        hash.codegen("zrust-mir-dependency-1");
        hash.external("caller", self.seed);
        hash.source(self.command.root, cache.contentsHash(self.manifest));
        hash.external(self.archive, cache.contentsHash(archive));
        hash.external(self.metadata, cache.contentsHash(metadata));
        return .{ .key = hash.final(), .logical = self.metadata, .emitted = emitted, .archive = archive, .metadata = metadata };
    }

    pub fn load(self: Record, init: std.process.Init, store: storage.Store, mir_key: Fingerprint) !?Binding {
        const gen = self.generation orelse return null;
        if (!eql(u8, &mir_key, &gen.key)) return error.ChangedInputs;
        const pair = try store.read(init.arena.allocator(), init.io, .dependency, gen.key) orelse return error.MissingNativeArtifact;
        const result = self.binding(pair.bytes[0..pair.split], pair.bytes[pair.split..], gen.emitted);
        if (!eql(u8, &gen.key, &result.key)) return error.ChangedInputs;
        return result;
    }

    pub fn compile(self: Record, init: std.process.Init, env: *const Env, rustc: Bytes) !Binding {
        const dir = try recheck.scratch(init);
        defer recheck.cleanup(init.io, dir);
        _ = try self.recipe.runIn(init, env, rustc, self.manifest, dir);
        const arena = init.arena.allocator();
        const archive = try Path.join(arena, &.{ dir, Path.basename(self.archive) });
        const meta = try Path.join(arena, &.{ dir, Path.basename(self.metadata) });
        const cwd = std.Io.Dir.cwd();
        return self.binding(try cwd.readFileAlloc(init.io, archive, arena, .limited(storage.limit)), try cwd.readFileAlloc(init.io, meta, arena, .limited(storage.limit)), "");
    }

    // The root needs metadata only. Give it the exact bytes that will be
    // paired with the archive for the native binding, even on later root edits.
    pub fn recheckCaller(self: *Record, init: std.process.Init, env: *const Env, rustc: Bytes, root: recheck.Recipe, expected: Bytes, dep: *Binding) !Bytes {
        const arena = init.arena.allocator();
        const dir = try recheck.scratch(init);
        defer recheck.cleanup(init.io, dir);
        dep.emitted = try Path.join(arena, &.{ dir, Path.basename(self.metadata) });
        try storage.materialize(init.io, dep.emitted, dep.metadata, 0o600);
        const argv = try arena.dupe(Bytes, root.argv);
        var matched = false;
        for (argv[1..], 1..) |*arg, i| {
            if (!eql(u8, argv[i - 1], "--extern")) continue;
            if (matched or !eql(u8, @import("../rustc_args.zig").namedValue(arg.*, "parser") orelse return error.ChangedCommand, self.metadata)) return error.ChangedCommand;
            arg.* = try std.mem.concat(arena, u8, &.{ "parser=", dep.emitted });
            matched = true;
        }
        if (!matched) return error.ChangedCommand;
        self.generation = .{ .key = dep.key, .emitted = dep.emitted };
        var rerun = root;
        rerun.argv = argv;
        return rerun.runIn(init, env, rustc, expected, dir);
    }
};
