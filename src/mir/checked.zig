//! Cargo still schedules the entire graph. Only its selected library command
//! can replay a private shim stream. The parent publishes after Cargo exits
//! successfully and the runner accepts the complete reachable MIR graph.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const recheck = @import("recheck.zig");
const inputs = @import("inputs.zig");
const Store = @import("adapter_store.zig").Store;
const Cache = @import("adapter_key.zig").Cache;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Timestamp = std.Io.Timestamp;
const Fingerprint = cache.Fingerprint;
const eql = std.mem.eql;
const prefix = "zrust-cache ";
const dep_prefix = "zrust-dependency ";
const edge_prefix = "zrust-externs ";

fn transitive(env: *const std.process.Environ.Map) ?Bytes {
    const value = env.get(recheck.flag) orelse return null;
    const named = @import("../rustc_args.zig").namedValue;
    return named(value, "deps") orelse named(value, "shared");
}

// Cargo's artifact messages lack reverse edges. Only eligible local
// consumers may need full commands. Never retain registry arguments.
pub const Edge = struct {
    dep_info: Bytes,
    files: []const Bytes,
    name: Bytes,
    recipe: ?recheck.Recipe = null,
};
const directory = "ZRUST_MIR_STORE";
const identity = "ZRUST_MIR_IDENTITY";

// A Cargo config or build script can set environment variables in the
// selected compiler process. Do not let one redirect the parent's request.
fn request(env: *const std.process.Environ.Map) Fingerprint {
    var hash = cache.Hasher.init();
    for ([_]Bytes{ identity, directory, recheck.flag, "ZRUST_MIR_ROOT", "ZRUST_MIR_NATIVE", "ZRUST_RUN_MIR", "ZRUST_ZRMIR_ONLY", "ZRUST_CODEGEN", "RUSTC" }) |name| hash.env(name, env.get(name));
    return hash.final();
}

// The parent needs the exact search set seen inside the wrapper. Cargo
// artifact messages alone do not describe additional files in -L directories.
pub const Evidence = struct {
    recipe: ?recheck.Recipe = null,
    command: inputs.Command,
    deps: Fingerprint,
    key: Fingerprint,
};

pub const Session = struct {
    evidence: ?Evidence = null,
    parser: ?recheck.Recipe = null,
    leaf: ?recheck.Recipe = null,
    edges: std.ArrayList(Edge) = .empty,
    expected: Fingerprint,
    store: Store,
    installation: cache.Hasher,
    lookup_ns: i96,
    hit: bool = false,
    key: Fingerprint = undefined,
    manifest: Bytes = "",
    payload: Bytes = "",

    pub fn start(init: std.process.Init, config: Cache, rustc: []const Bytes, env: *std.process.Environ.Map) !Session {
        const arena = init.arena.allocator();
        const io = init.io;
        const begin = Timestamp.now(io, .awake);
        const store = Store.open(io, config.path) catch |err| switch (err) {
            error.UnsafeAdapterCache => return error.UnsafeMirCache,
            else => return err,
        };
        errdefer store.close(io);
        if (config.record != null) try env.put("ZRUST_MIR_WARM", "1");
        const installation = try config.identity(arena, io, rustc);
        var hash = installation;
        hash.codegen("zrust-checked-mir-1");
        try env.put(identity, &std.fmt.bytesToHex(hash.final(), .lower));
        try env.put(directory, try store.dir.realPathFileAlloc(io, ".", arena));
        for ([_]Bytes{ "RUSTC_WORKSPACE_WRAPPER", "RUSTC_WRAPPER" }) |key| {
            if (env.get(key)) |value| if (value.len != 0) return error.ConflictingRustcWrapper;
        }
        // Include registry crates when proving the edited crate has
        // no other consumer, even through a Cargo patch.
        const exe = try std.process.executablePathAlloc(io, arena);
        const all = transitive(env) != null;
        try env.put("RUSTC_WORKSPACE_WRAPPER", if (all) "" else exe);
        try env.put("RUSTC_WRAPPER", if (all) exe else "");
        return .{ .expected = request(env), .store = store, .installation = installation, .lookup_ns = elapsed(io, begin) };
    }

    // Keep fresh Cargo messages for native artifact checks. Only the shim's
    // private imports and dump belong in a reusable entry.
    pub fn collect(self: *Session, arena: Allocator, stdout: Bytes) !Bytes {
        var messages: std.ArrayList(u8) = .empty;
        var payload: std.ArrayList(u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, stdout, '\n');
        var seen = false;
        // Two crates of the graph can have one name, as two versions of a package do. Which of them an edit concerns is
        // then unknown, so neither is taken for it: the next run asks Cargo.
        var ambiguous = false;
        while (lines.next()) |line| {
            if (std.mem.startsWith(u8, line, prefix)) {
                if (seen) return error.DuplicateMir;
                seen = true;
                var parts = std.mem.splitScalar(u8, line[prefix.len..], ' ');
                if (!eql(u8, parts.first(), &std.fmt.bytesToHex(self.expected, .lower))) return error.ChangedMirRequest;
                self.lookup_ns += try std.fmt.parseInt(u64, parts.next() orelse return error.InvalidMirReceipt, 10);
                const status = parts.next() orelse return error.InvalidMirReceipt;
                if (parts.next()) |data| {
                    const bytes = try std.fmt.hexToBytes(try arena.alloc(u8, data.len / 2), data);
                    self.evidence = try std.json.parseFromSliceLeaky(Evidence, arena, bytes, .{});
                }
                if (eql(u8, status, "hit")) {
                    self.hit = true;
                } else if (!eql(u8, status, "skip")) {
                    if (status.len <= 64) return error.InvalidMirReceipt;
                    _ = try std.fmt.hexToBytes(&self.key, status[0..64]);
                    self.manifest = try std.fmt.hexToBytes(try arena.alloc(u8, (status.len - 64) / 2), status[64..]);
                }
            } else if (std.mem.startsWith(u8, line, dep_prefix) or std.mem.startsWith(u8, line, edge_prefix)) {
                const edge = std.mem.startsWith(u8, line, edge_prefix);
                const len = if (edge) edge_prefix.len else dep_prefix.len;
                var parts = std.mem.splitScalar(u8, line[len..], ' ');
                if (!eql(u8, parts.first(), &std.fmt.bytesToHex(self.expected, .lower))) return error.ChangedMirRequest;
                const data = parts.rest();
                const bytes = try std.fmt.hexToBytes(try arena.alloc(u8, data.len / 2), data);
                if (edge) {
                    try self.edges.append(arena, try std.json.parseFromSliceLeaky(Edge, arena, bytes, .{}));
                } else {
                    const record = try std.json.parseFromSliceLeaky(struct { parser: bool, recipe: recheck.Recipe }, arena, bytes, .{});
                    const slot = if (record.parser) &self.parser else &self.leaf;
                    if (slot.* != null) ambiguous = true;
                    slot.* = record.recipe;
                }
            } else if (line[0] == '{') {
                try messages.print(arena, "{s}\n", .{line});
            } else {
                try payload.print(arena, "{s}\n", .{line});
            }
        }
        if (!seen or payload.items.len == 0 or !std.mem.endsWith(u8, stdout, "\n")) return error.MissingMir;
        if (ambiguous) {
            self.parser = null;
            self.leaf = null;
        }
        self.payload = payload.items;
        try messages.appendSlice(arena, self.payload);
        return messages.items;
    }

    pub fn publish(self: Session, io: std.Io) !i96 {
        if (self.manifest.len == 0) return 0;
        const begin = Timestamp.now(io, .awake);
        try self.store.write(io, .mir, self.key, self.manifest, self.payload);
        return elapsed(io, begin);
    }
};

fn elapsed(io: std.Io, begin: Timestamp) i96 {
    return begin.durationTo(.now(io, .awake)).toNanoseconds();
}

fn receipt(init: std.process.Init, ns: i96, status: Bytes) !void {
    const line = try std.fmt.allocPrint(init.arena.allocator(), prefix ++ "{x} {d} {s}\n", .{ request(init.environ_map), ns, status });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

fn checkedReceipt(init: std.process.Init, ns: i96, status: Bytes, evidence: Evidence) !void {
    if (!init.environ_map.contains("ZRUST_MIR_WARM") or eql(u8, status, "skip")) return receipt(init, ns, status);
    const arena = init.arena.allocator();
    const data = try std.json.Stringify.valueAlloc(arena, evidence, .{});
    try receipt(init, ns, try std.fmt.allocPrint(arena, "{s} {x}", .{ status, data }));
}

fn runFresh(init: std.process.Init, argv: []const Bytes, ns: i96) !u8 {
    try receipt(init, ns, "skip");
    return std.process.replace(init.io, .{ .argv = argv });
}

// The key covers the bytes of the compiler the parent identified, which it hands Cargo as RUSTC. Without RUSTC (the
// rustup fallback) Cargo runs a project's `build.rustc` instead, a program whose bytes no key covers.
fn identifiedCompiler(env: *const std.process.Environ.Map, argv: []const Bytes) bool {
    const rustc = env.get("RUSTC") orelse return false;
    return argv.len != 0 and rustc.len != 0 and eql(u8, argv[0], rustc);
}

test "two crates of one name are taken for neither, and the run goes on" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const expected: Fingerprint = @splat(7);
    const tag = std.fmt.bytesToHex(expected, .lower);
    const recipe: recheck.Recipe = .{ .argv = &.{"rustc"}, .cwd = "/", .env = expected };
    const Record = struct { parser: bool, recipe: recheck.Recipe };
    const parser = try std.json.Stringify.valueAlloc(arena, Record{ .parser = true, .recipe = recipe }, .{});
    const leaf = try std.json.Stringify.valueAlloc(arena, Record{ .parser = false, .recipe = recipe }, .{});
    for ([_]usize{ 1, 2, 3 }) |parsers| {
        var stdout: std.ArrayList(u8) = .empty;
        for (0..parsers) |_| try stdout.print(arena, dep_prefix ++ "{s} {x}\n", .{ &tag, parser });
        try stdout.print(arena, dep_prefix ++ "{s} {x}\n", .{ &tag, leaf });
        try stdout.print(arena, prefix ++ "{s} 0 skip\npayload\n", .{&tag});
        var session: Session = .{ .expected = expected, .store = undefined, .installation = undefined, .lookup_ns = 0 };
        _ = try session.collect(arena, stdout.items);
        try std.testing.expectEqual(parsers == 1, session.parser != null);
        try std.testing.expectEqual(parsers == 1, session.leaf != null);
        try std.testing.expectEqualStrings("payload\n", session.payload);
    }
}

test "only the identified compiler may use the checked MIR cache" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    // As the wrapper gets it: the compiler Cargo runs, then its arguments.
    const argv = [_]Bytes{ "/toolchain/bin/rustc", "--crate-name", "parser" };
    try std.testing.expect(!identifiedCompiler(&env, &argv));
    try env.put("RUSTC", "");
    try std.testing.expect(!identifiedCompiler(&env, &argv));
    try env.put("RUSTC", "/project/tools/rustc-script");
    try std.testing.expect(!identifiedCompiler(&env, &argv));
    try std.testing.expect(!identifiedCompiler(&env, argv[0..0]));
    try env.put("RUSTC", "/toolchain/bin/rustc");
    try std.testing.expect(identifiedCompiler(&env, &argv));
}

fn commandKey(init: std.process.Init, argv: []const Bytes, deps: Fingerprint) !Fingerprint {
    const env = init.environ_map;
    var hash = cache.Hasher.init();
    hash.toolchain(&request(env));
    hash.flag(try std.process.currentPathAlloc(init.io, init.arena.allocator()));
    for (argv) |arg| hash.flag(arg);
    for ([_]Bytes{
        "CARGO_MANIFEST_DIR",       "RUSTC_BOOTSTRAP", "RUSTC_FORCE_UNSTABLE", "RUSTFLAGS",         "CARGO_ENCODED_RUSTFLAGS",
        "MACOSX_DEPLOYMENT_TARGET", "SDKROOT",         "DEVELOPER_DIR",        "DYLD_LIBRARY_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
    }) |key| hash.env(key, env.get(key));
    hash.external("cargo", deps);
    return hash.final();
}

fn dependencyReceipt(init: std.process.Init, comptime tag: Bytes, record: anytype) !void {
    const arena = init.arena.allocator();
    const data = try std.json.Stringify.valueAlloc(arena, record, .{});
    const line = try std.fmt.allocPrint(arena, tag ++ "{x} {x}\n", .{ request(init.environ_map), data });
    try std.Io.File.stdout().writeStreamingAll(init.io, line);
}

pub fn wrapper(init: std.process.Init, argv: []const Bytes, backend: Bytes) !u8 {
    const io = init.io;
    const arena = init.arena.allocator();
    const start = Timestamp.now(io, .awake);
    // Probes and other workspace members must run exactly as Cargo requested.
    for (argv[1..]) |arg| {
        if (eql(u8, arg, backend)) break;
    } else {
        // Only a successful Cargo build with a matching artifact can
        // authorize this command. Do not delay pipelined metadata delivery.
        const env = init.environ_map;
        if (!identifiedCompiler(env, argv)) return std.process.replace(io, .{ .argv = argv });
        const leaf = transitive(env);
        const name = env.get("CARGO_CRATE_NAME") orelse "";
        const parser = eql(u8, name, "parser");
        if ((parser and (leaf != null or eql(u8, env.get(recheck.flag) orelse "", "deps"))) or
            (leaf != null and eql(u8, name, leaf.?)))
        {
            if (try recheck.Recipe.capture(init, argv)) |recipe| {
                try dependencyReceipt(init, dep_prefix, .{ .parser = parser, .recipe = recipe });
            }
        } else if (leaf != null) {
            if (inputs.Command.parse(arena, argv) catch null) |cmd| {
                const shared = std.mem.startsWith(u8, env.get(recheck.flag).?, "shared=");
                try dependencyReceipt(init, edge_prefix, Edge{
                    .dep_info = cmd.dep_info,
                    .files = cmd.files,
                    .name = name,
                    .recipe = if (shared and !std.fs.path.isAbsolute(cmd.root)) try recheck.Recipe.capture(init, argv) else null,
                });
            }
        }
        return std.process.replace(io, .{ .argv = argv });
    }
    if (!identifiedCompiler(init.environ_map, argv)) return runFresh(init, argv, elapsed(io, start));
    const command = inputs.Command.parse(arena, argv) catch return runFresh(init, argv, elapsed(io, start));
    const deps = command.initialDependencies(arena, io) catch return runFresh(init, argv, elapsed(io, start));
    const key = try commandKey(init, argv, deps);
    const evidence: Evidence = .{ .recipe = try recheck.Recipe.capture(init, argv), .key = key, .command = command, .deps = deps };
    const store = try Store.open(io, init.environ_map.get(directory) orelse return error.InvalidMirReceipt);
    defer store.close(io);
    if (try store.read(arena, io, .mir, key)) |pair| {
        if (inputs.current(init, pair.bytes[0..pair.split], null) catch false) {
            try checkedReceipt(init, elapsed(io, start), "hit", evidence);
            try std.Io.File.stdout().writeStreamingAll(io, pair.bytes[pair.split..]);
            return 0;
        }
    }
    const ns = elapsed(io, start);
    const started = Timestamp.now(io, .real).nanoseconds;
    var child = try std.process.spawn(io, .{ .argv = argv });
    const term = try child.wait(io);
    if (term != .exited) return error.FrontendTerminated;
    if (term.exited != 0) return term.exited;
    const proof = proofFor(init, command, key, deps, started) catch "skip";
    try checkedReceipt(init, ns, proof, evidence);
    return 0;
}

fn proofFor(init: std.process.Init, command: inputs.Command, key: Fingerprint, deps: Fingerprint, started: i96) !Bytes {
    const arena = init.arena.allocator();
    const manifest = try command.manifest(init);
    if (!try inputs.current(init, manifest, started) or !eql(u8, &deps, &try command.dependencies(arena, init.io))) return error.ChangedInputs;
    return std.fmt.allocPrint(arena, "{x}{x}", .{ key, manifest });
}
