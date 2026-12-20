//! A warm entry is an index into the two verified caches. It cannot
//! supply a graph or executable code on its own. All checks precede dispatch.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const dependency = @import("dependency.zig");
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

const Fence = @import("fence.zig").Fence;

const Record = struct {
    queries: keying.Queries,
    installation: Fingerprint,
    tools: Fingerprint,
    graph: Fingerprint,
    evidence: checked.Evidence,
    parser: ?dependency.Record = null,
    upstream: []dependency.Record = &.{},

    mir: Fingerprint,
    adapter: ?Fingerprint,

    fn chain(self: *const Record) project.Chain {
        return .{
            .parser = if (self.parser) |*p| p else null,
            .upstream = self.upstream,
        };
    }
};

pub const Hit = struct {
    installation: cache.Hasher,
    payload: Bytes,
    messages: Bytes,
    edit: ?Edit = null,
    replacement: ?dependency.Binding = null,
    adapter: ?Fingerprint,
};

const Edit = struct {
    env: std.process.Environ.Map,
    expected: Bytes,
    previous: Bytes,
    dep_env: ?std.process.Environ.Map = null,
    upstream_envs: []std.process.Environ.Map = &.{},
    record: Record,
};

// All intermediate consumers depend only on the first (edited) library
// within this set. Parser receives the entire generation.
fn parents(bindings: []const dependency.Binding, index: usize) []const dependency.Binding {
    return bindings[0..@min(index, 1)];
}

pub const Attempt = struct {
    worker: ?*@import("resident.zig").Worker = null,
    recheck: bool = false,
    rechecked: bool = false,
    recheck_deps: bool = false,
    transitive: ?Bytes = null,
    shared: bool = false,
    dep_analyses: usize = 0,
    consumer_recheck_ns: i96 = 0,
    transitive_recheck_ns: i96 = 0,
    dep_recheck_ns: i96 = 0,
    recheck_ns: i96 = 0,
    graph_overlap_ns: i96 = 0,
    fence: ?*Fence = null,
    watches_reused: bool = false,
    confirmed: bool = false,
    export_reused: bool = false,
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

    pub fn begin(init: std.process.Init, config: keying.Cache, rustc: []const Bytes, manifest: Bytes, package: Bytes, root: Bytes, native: ?Bytes, adapter: ?Bytes, recheck: bool, recheck_deps: bool, transitive: ?Bytes, shared: bool) !Attempt {
        const started = Timestamp.now(init.io, .real).nanoseconds;
        const arena = init.arena.allocator();
        const file = try Dir.cwd().realPathFileAlloc(init.io, manifest, arena);
        var hash = cache.Hasher.init();
        hash.codegen(if (shared) "zrust-recheck-shared-1" else if (recheck_deps) "zrust-recheck-deps-1" else if (recheck) "zrust-recheck-1" else "zrust-warm-1");
        if (config.worker) |exe| hash.env("resident", exe);
        if (transitive) |name| hash.env("transitive", name);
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
        return .{ .shared = shared, .transitive = transitive, .recheck_deps = recheck_deps, .recheck = recheck, .init = init, .config = config, .rustc = rustc, .root = std.fs.path.dirname(file) orelse return error.UntrackedInput, .key = hash.final(), .started = started };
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
        return pair;
    }

    fn checkDependencies(self: Attempt, evidence: checked.Evidence, started: ?i96) !void {
        const deps = try evidence.command.dependenciesWithMemo(self.init.arena.allocator(), self.init.io, started, self.config.memo);
        if (!eql(u8, &deps, &evidence.deps)) return error.ChangedInputs;
    }

    fn verify(self: Attempt, record: Record, messages: Bytes, started: ?i96, overlap: bool) !cache.Hasher {
        const init = self.init;
        const arena = init.arena.allocator();
        const tools = try keying.tools(arena, init.io, init.environ_map, record.queries, self.config.memo);
        if (!eql(u8, &tools, &record.tools)) return error.ChangedTools;
        var config = self.config;
        config.replay = record.queries;
        const installation = try config.identity(arena, init.io, self.rustc);
        var check = installation;
        if (!eql(u8, &record.installation, &check.final())) return error.ChangedTools;
        if (record.parser) |p| try p.verify(init, self.root, self.rustc[0], started);
        if (record.upstream.len != 0) {
            const leaf = record.upstream[0];
            if (record.parser == null or (!self.shared and record.upstream.len != 1) or
                !eql(u8, leaf.name, self.transitive orelse return error.ChangedCommand)) return error.ChangedCommand;
            for (record.upstream) |dep| {
                if ((dep.generation == null) != (leaf.generation == null)) return error.ChangedInputs;
                try dep.verify(init, self.root, self.rustc[0], started);
            }
        }
        if (!overlap) try self.checkGraph(record, messages, started, null);
        return installation;
    }

    fn checkGraph(self: Attempt, record: Record, messages: Bytes, started: ?i96, fence: ?*Fence) !void {
        var chain = record.chain();
        chain.memo = self.config.memo;
        chain.fence = fence;
        const graph = try project.fingerprint(self.init, self.root, messages, record.evidence.command, started, chain);
        if (!eql(u8, &record.graph, &graph)) return error.ChangedProject;
    }

    const Verified = struct { expected: Bytes, installation: cache.Hasher };

    // The three read sets are independent. Tool and dependency digests
    // have separate maps. No outstanding task may outlive this request.
    fn residentInputs(self: Attempt, record: Record, messages: Bytes, manifest: Bytes, started: ?i96) !?Verified {
        var tools = self;
        tools.config.memo = &self.worker.?.tools;
        const io = self.init.io;
        var installation = io.async(verify, .{ tools, record, messages, started, true });
        defer _ = installation.cancel(io) catch {};
        var dependencies = io.async(checkDependencies, .{ self, record.evidence, started });
        defer dependencies.cancel(io) catch {};
        const expected = try inputs.observe(self.init, manifest, started, self.root, self.recheck and started == null) orelse return null;
        try dependencies.await(io);
        return .{ .expected = expected, .installation = try installation.await(io) };
    }

    pub fn lookup(self: *Attempt, env: *const std.process.Environ.Map, adapter: ?Bytes) !?Hit {
        const init = self.init;
        const arena = init.arena.allocator();
        const store = try Store.open(init.io, self.config.path);
        defer store.close(init.io);
        const pair = try store.read(arena, init.io, .warm, self.key) orelse return null;
        if (self.worker) |w| try w.check(pair.bytes);
        var record = try std.json.parseFromSliceLeaky(Record, arena, pair.bytes[0..pair.split], .{});
        if ((adapter != null) != (record.adapter != null)) return null;
        const messages = pair.bytes[pair.split..];
        const entry = try self.source(store, record.evidence);
        if (!eql(u8, &record.mir, &cache.contentsHash(entry.bytes))) return null;
        const manifest = entry.bytes[0..entry.split];
        const verified: Verified = if (self.worker != null) blk: {
            const checks = try self.residentInputs(record, messages, manifest, null) orelse return null;
            if (self.worker.?.child == null or eql(u8, checks.expected, manifest))
                try self.checkGraph(record, messages, null, null);
            break :blk checks;
        } else blk: {
            try self.checkDependencies(record.evidence, null);
            const observed = try inputs.observe(init, manifest, null, self.root, self.recheck) orelse return null;
            break :blk .{ .expected = observed, .installation = try self.verify(record, messages, null, false) };
        };
        const expected = verified.expected;
        const root_changed = !eql(u8, expected, manifest);
        var hit: Hit = .{ .installation = verified.installation, .payload = entry.bytes[entry.split..], .messages = messages, .adapter = record.adapter };
        var dep_env: ?std.process.Environ.Map = null;
        var upstream_envs: []std.process.Environ.Map = &.{};
        if (record.parser) |*parser| {
            if (!self.recheck_deps) return null;
            // Load the old chain before accepting any edits. A missing or
            // mixed generation cannot authorize a partial rebuild.
            var previous: []dependency.Binding = &.{};
            if (record.upstream.len != 0) {
                const leaf = &record.upstream[0];
                if (leaf.generation != null) {
                    previous = try arena.alloc(dependency.Binding, record.upstream.len);
                    for (record.upstream, 0..) |item, i| {
                        previous[i] = try item.load(init, store, parents(previous, i)) orelse return error.ChangedInputs;
                    }
                }
                const current = try inputs.observe(init, leaf.manifest, null, self.root, !root_changed) orelse return null;
                if (!eql(u8, current, leaf.manifest)) {
                    upstream_envs = try arena.alloc(std.process.Environ.Map, record.upstream.len);
                    for (record.upstream, 0..) |item, i| {
                        upstream_envs[i] = try item.recipe.directEnv(init, env, record.queries.compiler);
                    }
                    leaf.manifest = current;
                }
            }
            hit.replacement = try parser.load(init, store, previous);
            if (hit.replacement) |dep| {
                if (!eql(u8, &dep.key, &record.evidence.key)) return error.ChangedInputs;
            } else if (previous.len != 0) return error.ChangedInputs;
            const current = try inputs.observe(init, parser.manifest, null, self.root, !root_changed and upstream_envs.len == 0) orelse return null;
            if (upstream_envs.len != 0 or !eql(u8, current, parser.manifest)) {
                dep_env = try parser.recipe.directEnv(init, env, record.queries.compiler);
                parser.manifest = current;
            }
        }
        const prime = if (self.worker) |w| w.child == null else false;
        if (prime or root_changed or dep_env != null) {
            const recipe = record.evidence.recipe orelse return null;
            try recipe.validate(init, self.rustc[0], self.root, .{ .caller = self.config.shim }, record.evidence.command);
            // A corrupt or missing adapter belongs on the ordinary Cargo path.
            // Its identity and symbols are checked again against the new MIR.
            if (adapter) |path| {
                const adapters = try Store.open(init.io, path);
                defer adapters.close(init.io);
                _ = try adapters.read(arena, init.io, .adapter, record.adapter.?) orelse return null;
            }
            hit.edit = .{ .upstream_envs = upstream_envs, .dep_env = dep_env, .env = try recipe.directEnv(init, env, record.queries.compiler), .expected = expected, .previous = manifest, .record = record };
        }
        return hit;
    }

    pub fn analyze(self: *Attempt, hit: *Hit) !Bytes {
        const edit = if (hit.edit) |*edit| edit else return hit.payload;
        // Once rustc starts, a failure must not retry through Cargo or
        // silently substitute the old MIR for the edited source.
        self.rechecked = true;
        if (edit.dep_env) |*env| {
            const start = Timestamp.now(self.init.io, .awake);
            var upstream: []const dependency.Binding = if (hit.replacement) |dep| dep.upstream else &.{};
            if (edit.upstream_envs.len != 0) {
                const fresh = try self.init.arena.allocator().alloc(dependency.Binding, edit.record.upstream.len);
                for (edit.record.upstream, edit.upstream_envs, 0..) |*item, *dep_env, i| {
                    fresh[i] = try item.compile(self.init, dep_env, self.rustc[0], parents(fresh, i));
                    self.dep_analyses += 1;
                    if (i == 0) self.transitive_recheck_ns = start.durationTo(.now(self.init.io, .awake)).toNanoseconds();
                }
                if (fresh.len > 1) self.consumer_recheck_ns = start.durationTo(.now(self.init.io, .awake)).toNanoseconds() - self.transitive_recheck_ns;
                upstream = fresh;
            }
            hit.replacement = try edit.record.parser.?.compile(self.init, env, self.rustc[0], upstream);
            self.dep_analyses += 1;
            self.dep_recheck_ns = start.durationTo(.now(self.init.io, .awake)).toNanoseconds();
            // Only a freshly checked dependency authorizes another adapter.
            hit.adapter = null;
        }
        const start = Timestamp.now(self.init.io, .awake);
        defer self.recheck_ns = start.durationTo(.now(self.init.io, .awake)).toNanoseconds();
        const recipe = edit.record.evidence.recipe.?;
        if (hit.replacement) |*dep| {
            edit.record.evidence.key = dep.key;
            return edit.record.parser.?.recheckCaller(self.init, &edit.env, self.rustc[0], recipe, edit.record.evidence.deps, edit.expected, dep);
        }
        if (self.worker) |w| {
            const call = try recipe.invocation(self.init, self.rustc[0], w.dir);
            const repeat = w.child != null;
            if (repeat) try Dir.cwd().deleteFile(self.init.io, call.command.dep_info);
            const prior = w.recalled(edit.expected);
            try w.start(self.init, &edit.env, call.args, recipe.cwd, prior != null);
            if (repeat) {
                // Only a pinned command with verified tools, search set and
                // binary dependencies can get here. Reject a changed project
                // before accepting even one byte of compiler output.
                const graph_start = Timestamp.now(self.init.io, .awake);
                const fresh = w.beginGraph();
                self.watches_reused = fresh == null;
                self.fence = &w.watches.?;
                try self.checkGraph(edit.record, hit.messages, self.started, fresh);
                self.graph_overlap_ns = graph_start.durationTo(.now(self.init.io, .awake)).toNanoseconds();
            }
            const payload = try w.finish(self.init);
            try call.verify(self.init, edit.expected);
            if (prior) |bytes| {
                // Fresh full analysis and matching dep-info are mandatory
                // even when the backend already exported this exact input.
                if (payload.len != 0) return error.InvalidMirResponse;
                self.export_reused = true;
                return self.init.arena.allocator().dupe(u8, bytes);
            }
            return payload;
        }
        return recipe.run(self.init, &edit.env, self.rustc[0], edit.expected);
    }

    pub fn refresh(self: *Attempt, hit: Hit, payload: Bytes, library: ?*@import("native.zig").Library) !void {
        const edit = hit.edit orelse return;
        const init = self.init;
        const arena = init.arena.allocator();
        const start = Timestamp.now(init.io, .awake);
        var record = edit.record;
        // Verify the unchanged Cargo baseline as well as the newly
        // checked inputs after all compiler invocations and binding.
        if (self.fence) |f| {
            var paths = init.io.async(Fence.verifyPaths, .{f});
            defer paths.cancel(init.io) catch {};
            _ = try self.residentInputs(record, hit.messages, edit.expected, self.started) orelse return error.ChangedInputs;
            try paths.await(init.io);
            self.confirmed = try f.poll();
            if (!self.confirmed) try self.checkGraph(record, hit.messages, self.started, null);
        } else {
            _ = try self.verify(record, hit.messages, self.started, false);
            try self.checkDependencies(record.evidence, self.started);
            if (!try inputs.currentAt(init, edit.expected, self.started, self.root)) return error.ChangedInputs;
        }
        const store = try Store.open(init.io, self.config.path);
        defer store.close(init.io);
        if (edit.dep_env != null) {
            const lib = library orelse return error.MissingNativeArtifact;
            record.adapter = lib.stats.key orelse return error.MissingNativeArtifact;
            try lib.publishPending(init.io);
            if (edit.upstream_envs.len != 0) {
                for (hit.replacement.?.upstream) |dep| try dep.publish(init.io, store);
            }
            try hit.replacement.?.publish(init.io, store);
        }
        record.mir = cache.contentsHash(try std.mem.concat(arena, u8, &.{ edit.expected, payload }));
        const data = try std.json.Stringify.valueAlloc(arena, record, .{});
        const before = Timestamp.now(init.io, .awake);
        try store.write(init.io, .mir, record.evidence.key, edit.expected, payload);
        self.mir_store_ns = before.durationTo(.now(init.io, .awake)).toNanoseconds();
        self.mir_stored = true;
        try store.write(init.io, .warm, self.key, data, hit.messages);
        if (self.worker) |w| {
            if (w.generation != null) w.remember(edit.previous, hit.payload);
            w.generation = cache.contentsHash(try std.mem.concat(arena, u8, &.{ data, hit.messages }));
        }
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
        var parser: ?dependency.Record = null;
        var upstream: []dependency.Record = &.{};
        if (self.recheck_deps and session.parser != null and evidence.recipe != null and evidence.command.files.len == 1) {
            parser = dependency.Record.capture(init, self.root, self.rustc[0], session.parser.?, "parser", evidence.recipe.?, evidence.key) catch null;
            if (parser != null and session.leaf != null and self.transitive != null) {
                if (dependency.Record.capture(init, self.root, self.rustc[0], session.leaf.?, self.transitive.?, null, evidence.key) catch null) |leaf| {
                    upstream = project.captureUpstream(init, self.root, self.rustc[0], &parser.?, leaf, session.edges.items, self.shared) catch &.{};
                }
            }
        }
        var chain: project.Chain = .{ .parser = if (parser) |*p| p else null, .upstream = upstream, .seed_edges = session.edges.items };
        const graph = project.fingerprint(init, self.root, kept, evidence.command, self.started, chain) catch |err| blk: {
            if (err != error.UnprovenChain) return err;
            // Keep ordinary warm hits and parser-only rechecks available.
            chain.upstream = &.{};
            upstream = &.{};
            break :blk try project.fingerprint(init, self.root, kept, evidence.command, self.started, chain);
        };
        // A concurrent writer can replace a .zmc at the same invocation key.
        // Bind the record to the exact stream the parent validated.
        const entry = try self.source(session.store, evidence);
        try self.checkDependencies(evidence, null);
        if (!try inputs.currentAt(init, entry.bytes[0..entry.split], self.started, self.root)) return error.ChangedInputs;
        const payload = entry.bytes[entry.split..];
        if (!eql(u8, payload, session.payload)) return error.ChangedInputs;
        var installation = session.installation;
        const record: Record = .{
            .parser = parser,
            .upstream = upstream,
            .queries = self.queries,
            .installation = installation.final(),
            .tools = try keying.tools(arena, init.io, init.environ_map, self.queries, self.config.memo),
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
