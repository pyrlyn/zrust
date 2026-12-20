//! The application never shares a process with rustc. Wait for successful frontend
//! completion before trusting even a complete dump (late diagnostics are possible).
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("main.zig");
const zrmir = @import("zrmir.zig");
const recheck_flag = @import("mir/recheck.zig").flag;
const Worker = @import("mir/resident.zig").Worker;
const warm = @import("mir/warm.zig");
const program = @import("mir/program.zig");
const dependency = @import("mir/native.zig");
const Bytes = []const u8;
const Timestamp = std.Io.Timestamp;
const checked = @import("mir/checked.zig");
const vm = @import("mir/vm.zig");
const imports = @import("mir/imports.zig");
const cli = @import("rustc_args.zig");
const target = @import("cargo.zig").target;
const toolchain = @import("build_options").rust_toolchain;
const usage =
    "usage: zrust-run-mir [--trace] [--no-jit] [--threshold=N] FILE.rs\n" ++
    "       zrust-run-mir [options] --manifest-path=PATH --package=PKG --root=CRATE::FUNCTION [--mir-cache=PRIVATE_DIR [--warm [--recheck [--recheck-deps [--recheck-transitive=CRATE [--recheck-shared]]]]]]\n" ++
    "       [--native=parser::is_rust_whitespace|core-char [--adapter-cache=PRIVATE_DIR]]\n" ++
    "       [--resident] with --warm --recheck and no native imports reads one newline per request.\n" ++
    "       Library mode writes a byte per Unicode scalar in ascending order.\n";

pub fn main(init: std.process.Init) !u8 {
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) {
        std.debug.print("zrust-run-mir requires {s}\n", .{target});
        return 2;
    }
    var diag: zrmir.Diagnostic = .{};
    return run(init, &diag, null, .now(init.io, .awake)) catch |err| {
        if (err == error.Usage) std.debug.print("{s}", .{usage}) else {
            std.debug.print("zrust-run-mir: {s}: {s}\n", .{ @errorName(err), diag.message });
        }
        return 2;
    };
}

fn serve(init: std.process.Init, diag: *zrmir.Diagnostic, bin: Bytes) !u8 {
    const exe = try std.fs.path.join(init.arena.allocator(), &.{ bin, "zrust-mir-rustc" });
    var worker: Worker = .{
        .tools = .{ .arena = init.arena.allocator() },
        .memo = .{ .arena = init.arena.allocator() },
        .dir = try @import("mir/recheck.zig").scratch(init),
        .exe = exe,
    };
    defer worker.close(init.io);
    var input: [1]u8 = undefined;
    while (true) {
        const n = std.Io.File.stdin().readStreaming(init.io, &.{&input}) catch |err| switch (err) {
            error.EndOfStream => return 0,
            else => return err,
        };
        if (n != 1 or input[0] != '\n') return error.InvalidRequest;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        var request = init;
        request.arena = &arena;
        diag.* = .{};
        worker.memo.hits = 0;
        worker.tools.hits = 0;
        worker.checked_leaf = false;
        const code = run(request, diag, &worker, .now(init.io, .awake)) catch |err| {
            diag.message = init.arena.allocator().dupe(u8, diag.message) catch "";
            return err;
        };
        if (code != 0) return code;
        worker.seeded = false;
        worker.seed_analyses = 0;
    }
}

fn run(init: std.process.Init, diag: *zrmir.Diagnostic, worker: ?*Worker, started: Timestamp) anyerror!u8 {
    const arena = init.arena.allocator();
    var options: vm.Options = .{ .io = init.io, .start = started };
    const args = try init.minimal.args.toSlice(arena);
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const bin = std.fs.path.dirname(exe) orelse return error.MissingBin;
    const shim = try std.fs.path.resolve(arena, &.{ bin, "..", "lib", "libzrust_shim.dylib" });
    const backend = try std.fmt.allocPrint(arena, "-Zcodegen-backend={s}", .{shim});
    if (args.len > 1 and init.environ_map.get("ZRUST_MIR_IDENTITY") != null and
        (std.mem.eql(u8, init.environ_map.get("RUSTC_WORKSPACE_WRAPPER") orelse "", exe) or
            std.mem.eql(u8, init.environ_map.get("RUSTC_WRAPPER") orelse "", exe)))
        return checked.wrapper(init, args[1..], backend);
    var resident = false;
    var reuse = false;
    var recheck = false;
    var recheck_deps = false;
    var transitive: ?[]const u8 = null;
    var shared = false;
    var mir_cache: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var manifest: ?[]const u8 = null;
    var package: ?[]const u8 = null;
    var root: ?[]const u8 = null;
    var native: ?[]const u8 = null;
    var adapter_cache: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--trace")) {
            options.trace = true;
        } else if (std.mem.eql(u8, arg, "--no-jit")) {
            options.jit = false;
        } else if (cli.namedValue(arg, "--manifest-path")) |v| {
            if (manifest != null or v.len == 0) return error.Usage;
            manifest = arg;
        } else if (cli.namedValue(arg, "--package")) |v| {
            if (package != null or v.len == 0) return error.Usage;
            package = arg;
        } else if (cli.namedValue(arg, "--root")) |v| {
            if (root != null or v.len == 0) return error.Usage;
            root = v;
        } else if (cli.namedValue(arg, "--native")) |v| {
            if (native != null) return error.Usage;
            native = v;
        } else if (std.mem.eql(u8, arg, "--recheck-shared")) {
            if (shared) return error.Usage;
            shared = true;
        } else if (cli.namedValue(arg, "--recheck-transitive")) |v| {
            if (transitive != null or v.len == 0 or std.mem.eql(u8, v, "parser") or std.ascii.isDigit(v[0])) return error.Usage;
            for (v) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return error.Usage;
            transitive = v;
        } else if (std.mem.eql(u8, arg, "--recheck-deps")) {
            if (recheck_deps) return error.Usage;
            recheck_deps = true;
        } else if (std.mem.eql(u8, arg, "--resident")) {
            if (resident) return error.Usage;
            resident = true;
        } else if (std.mem.eql(u8, arg, "--recheck")) {
            if (recheck) return error.Usage;
            recheck = true;
        } else if (std.mem.eql(u8, arg, "--warm")) {
            if (reuse) return error.Usage;
            reuse = true;
        } else if (cli.namedValue(arg, "--mir-cache")) |v| {
            if (mir_cache != null or v.len == 0) return error.Usage;
            mir_cache = v;
        } else if (cli.namedValue(arg, "--adapter-cache")) |v| {
            if (adapter_cache != null or v.len == 0) return error.Usage;
            adapter_cache = v;
        } else if (cli.namedValue(arg, "--threshold")) |v| {
            options.threshold = std.fmt.parseInt(u64, v, 10) catch return error.Usage;
            if (options.threshold == 0) return error.Usage;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        } else if (file == null and std.mem.endsWith(u8, arg, ".rs")) {
            // An absolute path cannot be mistaken for a rustc flag or response file.
            file = try std.Io.Dir.cwd().realPathFileAlloc(init.io, arg, arena);
        } else return error.Usage;
    }
    if (adapter_cache != null and native == null) return error.Usage;
    if (mir_cache != null and file != null) return error.Usage;
    if (shared and transitive == null) return error.Usage;
    if (transitive != null and !recheck_deps) return error.Usage;
    if (recheck and !reuse) return error.Usage;
    if (reuse and (mir_cache == null or (native != null and adapter_cache == null))) return error.Usage;
    var attempt: ?warm.Attempt = null;
    var session: ?checked.Session = null;
    defer if (session) |c| c.store.close(init.io);
    var env = try init.environ_map.clone(arena);
    try env.put("ZRUST_ZRMIR_ONLY", "1");
    try env.put("ZRUST_RUN_MIR", "1");
    try env.put("ZRUST_CODEGEN", "/dev/null");
    _ = env.swapRemove("ZRUST_MIR_WARM");
    _ = env.swapRemove(recheck_flag);
    _ = env.swapRemove("ZRUST_MIR_ROOT");
    _ = env.swapRemove("ZRUST_MIR_NATIVE");
    const flags: []const []const u8 = &.{
        backend,
        "-Copt-level=0",
        "-Cdebug-assertions=yes",
        "-Coverflow-checks=no",
        "-Cpanic=abort",
        "-Ccodegen-units=1",
        "-Clinker=/dev/null",
    };
    const mode = if (native) |v| try imports.Mode.parse(v) else null;
    if (recheck_deps and (!recheck or mode != .parser)) return error.Usage;
    var rustc = try driver.pinnedRustc(init, arena);
    if ((native != null or mir_cache != null) and rustc.len == 1 and !std.fs.path.isAbsolute(rustc[0]) and std.mem.indexOfScalar(u8, rustc[0], '/') != null) {
        const path = try std.Io.Dir.cwd().realPathFileAlloc(init.io, rustc[0], arena);
        rustc = try arena.dupe([]const u8, &.{path});
    }
    if (resident) {
        if (!recheck or native != null or manifest == null or package == null or root == null) return error.Usage;
        if (rustc.len != 1 or !std.mem.eql(u8, rustc[0], @import("build_options").rustc_path)) return error.UntrackedCompiler;
        if (worker == null) return serve(init, diag, bin);
    }
    const argv = if (file) |source| blk: {
        if (manifest != null or package != null or root != null or native != null) return error.Usage;
        break :blk try std.mem.concat(arena, []const u8, &.{
            rustc, flags, &.{ "--edition=2024", "--target=" ++ target, "--crate-type=bin", "-Funsafe-code", source },
        });
    } else blk: {
        const path_arg = manifest orelse return error.Usage;
        try env.put("ZRUST_MIR_ROOT", root orelse return error.Usage);
        if (native) |v| try env.put("ZRUST_MIR_NATIVE", v);
        // Cargo prepares host tools and dependencies normally. Only the selected
        // library gets the backend flags. Keep dump-only builds out of normal targets.
        const dir = try std.fs.path.join(arena, &.{ env.get("CARGO_TARGET_DIR") orelse "target", "zrust-mir" });
        try env.put("CARGO_TARGET_DIR", dir);
        try env.put("CARGO_BUILD_BUILD_DIR", dir);
        try env.put("CARGO_INCREMENTAL", "0");
        const by_content = adapter_cache != null or mir_cache != null;
        if (by_content) try env.put("CARGO_BUILD_FINGERPRINT", "content");
        // Before the session fingerprints the request, which RUSTC is part of.
        if (rustc.len == 1) try env.put("RUSTC", rustc[0]) else _ = env.swapRemove("RUSTC");
        if (recheck) try env.put(recheck_flag, if (transitive) |name|
            try std.mem.concat(arena, u8, &.{ if (shared) "shared=" else "deps=", name })
        else if (recheck_deps) "deps" else "1");
        if (mir_cache) |path| {
            var config: dependency.Cache = .{ .path = path, .env = init.environ_map, .shim = shim };
            if (worker) |w| {
                config.worker = w.exe;
                config.memo = &w.memo;
            }
            if (reuse) {
                const start = Timestamp.now(init.io, .awake);
                attempt = try warm.Attempt.begin(init, config, rustc, cli.namedValue(path_arg, "--manifest-path").?, package orelse return error.Usage, root.?, native, adapter_cache, recheck, recheck_deps, transitive, shared);
                var a = &attempt.?;
                a.worker = worker;
                const ready = preflight(a, mode, adapter_cache, &env, start, diag) catch |err| failed: {
                    if (a.rechecked or (worker != null and worker.?.pinned())) return err;
                    if (options.trace) std.debug.print("zrust-run-mir: warm miss: {s}\n", .{@errorName(err)});
                    diag.* = .{};
                    break :failed null;
                };
                if (ready) |hit| {
                    if (!a.rechecked) a.lookup_ns = start.durationTo(hit.frontend_done).toNanoseconds();
                    hit.traceWarm(options, a, !a.rechecked, 0, a.mir_store_ns);
                    return hit.execute(arena, options);
                }
                if (worker) |w| {
                    if (w.pinned()) return error.MissingResidentEvidence;
                }
                a.lookup_ns = start.durationTo(.now(init.io, .awake)).toNanoseconds();
                config.record = &a.queries;
            }
            session = try checked.Session.start(init, config, rustc, &env);
        }
        break :blk try std.mem.concat(arena, []const u8, &.{
            &.{ "rustup", "run", toolchain, "cargo", "rustc", "--offline", "--locked", "--lib", "--target=" ++ target, path_arg, package orelse return error.Usage },
            // A same-size edit can preserve mtime. Get current Cargo inputs even in that case.
            if (by_content) &.{"-Zchecksum-freshness"} else &.{},
            if (options.trace) &.{"--timings"} else &.{},
            if (native != null or reuse) &.{"--message-format=json-render-diagnostics"} else &.{},
            &.{ "--", "-Zinline-mir=no" },
            flags,
        });
    };
    const child = try std.process.run(arena, init.io, .{ .argv = argv, .environ_map = &env });
    if (child.stderr.len != 0) std.debug.print("{s}", .{child.stderr});
    if (child.term != .exited) return error.FrontendTerminated;
    if (child.term.exited != 0) return child.term.exited;

    // Private shim envelope. The unit itself still uses the checked binary ZRMIR codec.
    const messages = if (session) |*c| try c.collect(arena, child.stdout) else child.stdout;
    const payload = if (session) |c| c.payload else messages;
    var ready = try prepare(init, options, diag, root != null, mode, .{
        .messages = messages,
        .rustc = rustc,
        .cache = if (adapter_cache) |path| .{ .path = path, .env = init.environ_map, .shim = shim, .installation = if (session) |c| c.installation else null } else null,
    }, payload, session != null);
    if (session) |*c| {
        const store_ns = try c.publish(init.io);
        if (attempt) |*a| {
            try ready.bind(arena, init.io, diag);
            a.publish(c, messages, ready.library) catch |err| {
                if (options.trace) std.debug.print("zrust-run-mir: warm bypass: {s}\n", .{@errorName(err)});
            };
            if (worker) |w| {
                if (!a.stored) return error.MissingResidentEvidence;
                // Cargo established the command. Prime its private query graph
                // before returning the first answer, including on a cold start.
                w.seeded = true;
                w.seed_analyses = @intFromBool(!c.hit);
                return run(init, diag, worker, started);
            }
            ready.traceWarm(options, a, false, c.lookup_ns, store_ns);
        } else if (options.trace) {
            options.eventAt(ready.frontend_done, "frontend_done", " export_ns={d} rustc_rss={d} mir_hit={d} mir_stored={d} root_analyses={d} mir_lookup_ns={d} mir_store_ns={d}", .{
                if (c.hit) 0 else ready.export_ns, vm.peakRss(std.c.rusage.CHILDREN), @intFromBool(c.hit), @intFromBool(c.manifest.len != 0), @intFromBool(!c.hit), c.lookup_ns, store_ns,
            });
        }
    }
    if (attempt == null) {
        if (root != null) options.event("prepared", " functions={d} root={d}", .{ ready.graph.functions.len, ready.graph.root });
        try ready.bind(arena, init.io, diag);
    }
    return ready.execute(arena, options);
}

// Binding stays cache-only unless rustc just rebuilt the dependency.
// Never retry through Cargo once either compiler invocation has started.
fn preflight(a: *warm.Attempt, mode: ?imports.Mode, adapter: ?Bytes, env: *const std.process.Environ.Map, start: Timestamp, diag: *zrmir.Diagnostic) !?Prepared {
    var hit = try a.lookup(env, adapter) orelse return null;
    const init = a.init;
    a.lookup_ns = start.durationTo(.now(init.io, .awake)).toNanoseconds();
    const payload = try a.analyze(&hit);
    var ready = try prepare(init, .{ .io = init.io, .start = .now(init.io, .awake) }, diag, true, mode, .{
        .messages = try std.mem.concat(init.arena.allocator(), u8, &.{ hit.messages, payload }),
        .replacement = hit.replacement,
        .rustc = a.rustc,
        .cache = if (adapter) |path| .{ .path = path, .env = init.environ_map, .shim = a.config.shim, .installation = hit.installation, .required_key = hit.adapter } else null,
    }, payload, true);
    try ready.bind(init.arena.allocator(), init.io, diag);
    errdefer if (ready.library) |*lib| lib.close();
    try a.refresh(hit, payload, if (ready.library) |*lib| lib else null);
    return ready;
}

const Prepared = struct {
    module: zrmir.schema.Module,
    graph: program.Program,
    entry: vm.Entry,
    bindings: ?imports.Bindings,
    library: ?dependency.Library = null,
    frontend_done: Timestamp,
    prepared: Timestamp = undefined,
    bound: Timestamp = undefined,
    export_ns: u128,

    fn bind(self: *Prepared, arena: std.mem.Allocator, io: std.Io, diag: *zrmir.Diagnostic) !void {
        self.prepared = .now(io, .awake);
        if (self.bindings) |*b| self.library = try b.open(arena, io, &self.module, diag);
        self.bound = .now(io, .awake);
    }

    fn traceWarm(self: Prepared, options: vm.Options, a: *const warm.Attempt, hit: bool, lookup_ns: i96, store_ns: i96) void {
        if (!options.trace) return;
        if (a.worker) |w| options.eventAt(self.frontend_done, "resident", " pid={d} analyses={d} incremental_loaded={d} digest_hits={d} graph_overlap_ns={d} graph_confirmed={d} watches_reused={d} export_reused={d} checked_leaf={d}", .{
            w.child.?.id.?, w.analyses, @intFromBool(a.rechecked and w.analyses > 1), w.memo.hits + w.tools.hits, a.graph_overlap_ns, @intFromBool(a.confirmed), @intFromBool(a.watches_reused), @intFromBool(a.export_reused), @intFromBool(w.checked_leaf),
        });
        const seed = if (a.worker) |w| w.seeded else false;
        const seed_analyses = if (a.worker) |w| w.seed_analyses else 0;
        const analyses = seed_analyses + @as(usize, @intFromBool(!hit and !a.mir_hit));
        options.eventAt(self.frontend_done, "frontend_done", " export_ns={d} rustc_rss={d} mir_hit={d} mir_stored={d} root_analyses={d} mir_lookup_ns={d} mir_store_ns={d}" ++
            " warm_hit={d} warm_stored={d} warm_lookup_ns={d} warm_store_ns={d} cargo_runs={d} rechecked={d} recheck_ns={d} dep_analyses={d} dep_recheck_ns={d} transitive_recheck_ns={d} consumer_recheck_ns={d}", .{
            if (hit or a.mir_hit or a.export_reused) 0 else self.export_ns, vm.peakRss(std.c.rusage.CHILDREN), @intFromBool(hit or a.mir_hit), @intFromBool(a.mir_stored),
            analyses,                                                       lookup_ns,                         store_ns,                       @intFromBool(hit),
            @intFromBool(a.stored),                                         a.lookup_ns,                       a.store_ns,                     @intFromBool(seed or (!hit and !a.rechecked)),
            @intFromBool(a.rechecked),                                      a.recheck_ns,                      a.dep_analyses,                 a.dep_recheck_ns,
            a.transitive_recheck_ns,                                        a.consumer_recheck_ns,
        });
        options.eventAt(self.prepared, "prepared", " functions={d} root={d}", .{ self.graph.functions.len, self.graph.root });
    }

    fn execute(self: Prepared, arena: std.mem.Allocator, options: vm.Options) !u8 {
        if (self.library) |lib| {
            const stats = lib.stats;
            if (options.trace) options.eventAt(self.bound, "native_bound", " imports={d} bind_ns={d} cache_hit={d} cache_stored={d}" ++
                " cache_lookup_ns={d} cache_store_ns={d} build_ns={d}", .{
                self.bindings.?.count(), self.prepared.durationTo(self.bound).toNanoseconds(),
                @intFromBool(stats.hit), @intFromBool(stats.stored),
                stats.lookup_ns,         stats.store_ns,
                stats.build_ns,
            });
        }
        return vm.execute(arena, &self.module, self.entry, self.graph, options, self.library);
    }
};

fn prepare(init: std.process.Init, options: vm.Options, diag: *zrmir.Diagnostic, library: bool, mode: ?imports.Mode, source: imports.Bindings, payload: Bytes, cached: bool) !Prepared {
    const arena = init.arena.allocator();
    var bindings = source;
    const dump = if (library) blk: {
        if (!std.mem.endsWith(u8, payload, "\n")) return error.MissingMir;
        const line = if (mode) |m| try bindings.parse(arena, m) else payload[0 .. payload.len - 1];
        break :blk try cargoDump(arena, line);
    } else payload;
    const header = @sizeOf(u128) + @sizeOf(u32);
    if (dump.len <= header or !zrmir.binary.isBinary(dump[header..])) return error.MissingMir;
    const export_ns = std.mem.readInt(u128, dump[0..16], .little);
    const symbol = std.mem.readInt(u32, dump[16..header], .little);
    const frontend_done = Timestamp.now(init.io, .awake);
    if (options.trace and !cached) options.eventAt(frontend_done, "frontend_done", " export_ns={d} rustc_rss={d}", .{ export_ns, vm.peakRss(std.c.rusage.CHILDREN) });
    const module = try zrmir.load(arena, dump[header..], diag);
    if (!std.mem.eql(u8, module.target.triple, target) or module.target.endian != .little or
        module.target.pointer_width != 64 or module.opt_level != .none or module.overflow_checks or
        module.panic_strategy != .abort) return error.UnexpectedProfile;
    const entry: vm.Entry = if (library) .{ .predicate = symbol } else .{ .binary_exit = symbol };
    const graph = try program.prepare(arena, &module, entry, diag, if (mode != null) &bindings else null);
    return .{ .module = module, .entry = entry, .graph = graph, .bindings = if (mode != null) bindings else null, .frontend_done = frontend_done, .export_ns = export_ns };
}

// Cargo treats compiler stdout as text. Require one fresh, intact envelope,
// including on a repeated launch where Cargo might consider a unit fresh.
fn cargoDump(arena: std.mem.Allocator, stdout: []const u8) ![]const u8 {
    const prefix = "zrust-mir ";
    if (!std.mem.startsWith(u8, stdout, prefix)) return error.MissingMir;
    const hex = stdout[prefix.len..];
    return try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
}

test {
    _ = checked;
    _ = @import("mir/fence.zig");
}
