//! A warm entry is an index into the two verified caches. It cannot
//! supply a graph or executable code on its own. All checks precede dispatch.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const checked = @import("checked.zig");
const inputs = @import("inputs.zig");
const project = @import("project.zig");
const keying = @import("adapter_key.zig");
const Store = @import("adapter_store.zig").Store;
const Library = @import("native.zig").Library;
const Fingerprint = cache.Fingerprint;
const Bytes = []const u8;
const Dir = std.Io.Dir;
const Timestamp = std.Io.Timestamp;
const eql = std.mem.eql;

const Record = struct {
    queries: keying.Queries,
    installation: Fingerprint,
    tools: Fingerprint,
    graph: Fingerprint,
    evidence: checked.Evidence,
    mir: Fingerprint,
    adapter: ?Fingerprint,
};

pub const Hit = struct {
    installation: cache.Hasher,
    payload: Bytes,
    messages: Bytes,
    edit: ?Edit = null,
    adapter: ?Fingerprint,
};

const Edit = struct {
    env: std.process.Environ.Map,
    expected: Bytes,
    record: Record,
};

pub const Attempt = struct {
    recheck: bool = false,
    rechecked: bool = false,
    recheck_ns: i96 = 0,
    mir_store_ns: i96 = 0,
    init: std.process.Init,
    config: keying.Cache,
    rustc: []const Bytes,
    key: Fingerprint,
    root: Bytes,
    started: i96,
    queries: keying.Queries = .{},
    lookup_ns: i96 = 0,
    store_ns: i96 = 0,
    stored: bool = false,
    mir_hit: bool = false,
    mir_stored: bool = false,

    pub fn begin(init: std.process.Init, config: keying.Cache, rustc: []const Bytes, manifest: Bytes, package: Bytes, root: Bytes, native: ?Bytes, adapter: ?Bytes, recheck: bool) !Attempt {
        const started = Timestamp.now(init.io, .real).nanoseconds;
        const arena = init.arena.allocator();
        const file = try Dir.cwd().realPathFileAlloc(init.io, manifest, arena);
        var hash = cache.Hasher.init();
        hash.codegen(if (recheck) "zrust-recheck-1" else "zrust-warm-1");
        hash.flag(try std.process.currentPathAlloc(init.io, arena));
        hash.flag(file);
        hash.flag(manifest);
        hash.flag(package);
        hash.flag(root);
        hash.env("import", native);
        hash.env("adapter", adapter);
        hash.flag(config.path);
        // A config can inject a variable into Cargo without exposing its
        // origin in dep-info. Keep a digest only, never save inherited values.
        const names = try arena.dupe(Bytes, init.environ_map.keys());
        std.mem.sort(Bytes, names, {}, keying.lessThan);
        for (names) |name| hash.env(name, init.environ_map.get(name));
        return .{ .recheck = recheck, .init = init, .config = config, .rustc = rustc, .root = std.fs.path.dirname(file) orelse return error.UntrackedInput, .key = hash.final(), .started = started };
    }

    fn source(self: Attempt, store: Store, evidence: checked.Evidence) !@import("adapter_store.zig").Pair {
        const init = self.init;
        const arena = init.arena.allocator();
        // Relative search paths belong to Cargo's cwd. A runner started
        // elsewhere must not check a different directory with the same name.
        if (self.rustc.len != 1 or !std.fs.path.isAbsolute(self.rustc[0])) return error.UntrackedCompiler;
        for (evidence.command.files) |file| if (!std.fs.path.isAbsolute(file)) return error.UntrackedInput;
        for (evidence.command.dirs) |dir| if (!std.fs.path.isAbsolute(dir)) return error.UntrackedInput;
        const pair = try store.read(arena, init.io, .mir, evidence.key) orelse return error.MissingMir;
        try self.checkDependencies(evidence);
        return pair;
    }

    fn checkDependencies(self: Attempt, evidence: checked.Evidence) !void {
        const deps = try evidence.command.dependencies(self.init.arena.allocator(), self.init.io);
        if (!eql(u8, &deps, &evidence.deps)) return error.ChangedInputs;
    }

    fn verify(self: Attempt, record: Record, messages: Bytes, started: ?i96) !cache.Hasher {
        const init = self.init;
        const arena = init.arena.allocator();
        const tools = try keying.tools(arena, init.io, init.environ_map, record.queries);
        if (!eql(u8, &tools, &record.tools)) return error.ChangedTools;
        var config = self.config;
        config.replay = record.queries;
        const installation = try config.identity(arena, init.io, self.rustc);
        var check = installation;
        if (!eql(u8, &record.installation, &check.final())) return error.ChangedTools;
        const graph = try project.fingerprint(init, self.root, messages, record.evidence.command, started);
        if (!eql(u8, &record.graph, &graph)) return error.ChangedProject;
        return installation;
    }

    pub fn lookup(self: *Attempt, env: *const std.process.Environ.Map, adapter: ?Bytes) !?Hit {
        const init = self.init;
        const arena = init.arena.allocator();
        const store = try Store.open(init.io, self.config.path);
        defer store.close(init.io);
        const pair = try store.read(arena, init.io, .warm, self.key) orelse return null;
        const record = try std.json.parseFromSliceLeaky(Record, arena, pair.bytes[0..pair.split], .{});
        if ((adapter != null) != (record.adapter != null)) return null;
        const messages = pair.bytes[pair.split..];
        const entry = try self.source(store, record.evidence);
        if (!eql(u8, &record.mir, &cache.contentsHash(entry.bytes))) return null;
        const manifest = entry.bytes[0..entry.split];
        const expected = try inputs.observe(init, manifest, null, self.root, self.recheck) orelse return null;
        const installation = try self.verify(record, messages, null);
        var hit: Hit = .{ .installation = installation, .payload = entry.bytes[entry.split..], .messages = messages, .adapter = record.adapter };
        if (!eql(u8, expected, manifest)) {
            const recipe = record.evidence.recipe orelse return null;
            try recipe.validate(init, self.rustc[0], self.root, self.config.shim, record.evidence.command);
            // A corrupt or missing adapter belongs on the ordinary Cargo path.
            // Its identity and symbols are checked again against the new MIR.
            if (adapter) |path| {
                const adapters = try Store.open(init.io, path);
                defer adapters.close(init.io);
                _ = try adapters.read(arena, init.io, .adapter, record.adapter.?) orelse return null;
            }
            hit.edit = .{ .env = try recipe.directEnv(init, env, record.queries.compiler), .expected = expected, .record = record };
        }
        return hit;
    }

    pub fn analyze(self: *Attempt, hit: Hit) !Bytes {
        const edit = hit.edit orelse return hit.payload;
        const start = Timestamp.now(self.init.io, .awake);
        // Once rustc starts, a failure must not retry through Cargo or
        // silently substitute the old MIR for the edited source.
        self.rechecked = true;
        defer self.recheck_ns = start.durationTo(.now(self.init.io, .awake)).toNanoseconds();
        return edit.record.evidence.recipe.?.run(self.init, &edit.env, self.rustc[0], edit.expected);
    }

    pub fn refresh(self: *Attempt, hit: Hit, payload: Bytes) !void {
        const edit = hit.edit orelse return;
        const init = self.init;
        const arena = init.arena.allocator();
        const start = Timestamp.now(init.io, .awake);
        var record = edit.record;
        // Require the same dependencies on both sides of rustc and binding.
        // Retain the original filtered Cargo messages. Only the checked root
        // may change, and a reader of a mixed generation must miss.
        _ = try self.verify(record, hit.messages, self.started);
        try self.checkDependencies(record.evidence);
        if (!try inputs.currentAt(init, edit.expected, self.started, self.root)) return error.ChangedInputs;
        const store = try Store.open(init.io, self.config.path);
        defer store.close(init.io);
        record.mir = cache.contentsHash(try std.mem.concat(arena, u8, &.{ edit.expected, payload }));
        const data = try std.json.Stringify.valueAlloc(arena, record, .{});
        const before = Timestamp.now(init.io, .awake);
        try store.write(init.io, .mir, record.evidence.key, edit.expected, payload);
        self.mir_store_ns = before.durationTo(.now(init.io, .awake)).toNanoseconds();
        self.mir_stored = true;
        try store.write(init.io, .warm, self.key, data, hit.messages);
        self.store_ns = start.durationTo(.now(init.io, .awake)).toNanoseconds() - self.mir_store_ns;
        self.stored = true;
    }

    pub fn publish(self: *Attempt, session: *const checked.Session, messages: Bytes, library: ?Library) !void {
        self.mir_hit = session.hit;
        self.mir_stored = session.manifest.len != 0;
        // A freshly loaded adapter can run even when its cache write failed.
        // Only a reusable adapter can back an index for the next process.
        const adapter = if (library) |lib| blk: {
            if (!lib.stats.hit and !lib.stats.stored) return;
            break :blk lib.stats.key orelse return;
        } else null;
        const evidence = session.evidence orelse return;
        const init = self.init;
        const arena = init.arena.allocator();
        const start = Timestamp.now(init.io, .awake);
        defer self.store_ns = start.durationTo(.now(init.io, .awake)).toNanoseconds();
        const kept = try project.artifacts(init, messages);
        const graph = try project.fingerprint(init, self.root, kept, evidence.command, self.started);
        // A concurrent writer can replace a .zmc at the same invocation key.
        // Bind the record to the exact stream the parent validated.
        const entry = try self.source(session.store, evidence);
        if (!try inputs.currentAt(init, entry.bytes[0..entry.split], self.started, self.root)) return error.ChangedInputs;
        const payload = entry.bytes[entry.split..];
        if (!eql(u8, payload, session.payload)) return error.ChangedInputs;
        var installation = session.installation;
        const record: Record = .{
            .queries = self.queries,
            .installation = installation.final(),
            .tools = try keying.tools(arena, init.io, init.environ_map, self.queries),
            .graph = graph,
            .evidence = evidence,
            .mir = cache.contentsHash(entry.bytes),
            .adapter = adapter,
        };
        const data = try std.json.Stringify.valueAlloc(arena, record, .{});
        try session.store.write(init.io, .warm, self.key, data, kept);
        self.stored = true;
    }
};
