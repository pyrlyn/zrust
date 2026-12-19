const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");
const codegen = @import("codegen.zig");
const zrmir = @import("zrmir.zig");
const object_cache = @import("object_cache.zig");
const zjit = @import("codegen/zjit.zig");
const atomics = @import("codegen/atomics.zig");
const atomics_native = @import("codegen/atomics_native.zig");
const atomic_symbols_macho = @import("codegen/atomic_symbols_macho.zig");
const compile = @import("codegen/compile.zig");
const llvm_library = @import("codegen/llvm_library.zig");
const backend_audit = @import("codegen/backend_audit.zig");

const usage =
    \\usage: zrust-codegen --in <file.zrmir>... --out <file>... [--emit=obj|llvm-ir] [--threads <n>] [--stdin]
    \\                     [--threads-max <n>]
    \\       zrust-codegen --check --in <file.zrmir>...
    \\       zrust-codegen --version
    \\
    \\  --in       the ZRMIR modules to compile, one codegen unit each
    \\  --out      where to write the results: one file for each module, in the same order
    \\  --emit     what to write: object files (the default) or the LLVM IR as text
    \\  --check    decode and validate the modules, generate nothing
    \\  --helpers  where to write the helper functions the atomics of what zjit compiles call, as one more object
    \\             file of the crate; nothing is written when no module needs one. Without it zjit refuses atomics.
    \\  --helpers-from  an earlier helpers object whose helpers the new one keeps: the shim passes the one of the
    \\             previous incremental session when it reuses units, whose objects may call them
    \\  --threads  how many modules to deal with at a time, this thread included (the default: one per core)
    \\  --stdin    read the modules from the standard input instead of the --in files, which then only name them:
    \\             each is its length in bytes (8, little-endian) followed by the module, in the order of --in.
    \\             A module is compiled as soon as it has arrived; nothing is read from or written to disk but the
    \\             --out files. The shim hands a build over this way, in the binary form of ZRMIR.
    \\  --threads-max  under --stdin, at most this many modules at a time: each byte that follows the last module
    \\             lets one more than --threads run. The shim sends one for each jobserver token it takes while the
    \\             crate compiles, and stops when the standard input closes, once every module has started.
    \\
    \\The modules are dealt with in parallel. The target, the CPU and the optimization level are the ones each
    \\module names.
    \\
    \\Environment:
    \\  ZRUST_VERIFY_IR=1              have LLVM verify the IR of every module before compiling it (the tests do)
    \\  ZRUST_VERIFY_IR=each           that, and verify it again after every pass of the pipeline
    \\  ZRUST_BACKEND=auto|llvm|zjit   the code generator: `auto`, the default, writes an unoptimized object file
    \\                                 with zjit and anything else with LLVM, and gives LLVM a module zjit refuses;
    \\                                 `zjit` makes that refusal an error
    \\  ZRUST_BACKEND=zjit-debug      strict native units, helper objects and object inspection
    \\  ZRUST_ZJIT_VERBOSE=1           print which modules zjit compiled and why it refused the others
    \\  ZRUST_ZJIT_VERBOSE=2           also list every refusal of a module zjit refused, with its place and ZRMIR
    \\  ZRUST_BACKEND_AUDIT=1         report native/cache and LLVM provider requests for each codegen process
    \\  ZRUST_OBJECT_CACHE=<dir>       keep the object files written in <dir>, keyed by the module's bytes, and copy
    \\                                 them from there instead of compiling a module again (off when unset): what
    \\                                 zjit writes and what LLVM writes alike, except under ZRUST_ZJIT_VERBOSE,
    \\                                 which only caches what goes straight to LLVM, so as to report on the rest
    \\  ZRUST_OBJECT_CACHE_MAX_MB=<n>  trim the object cache to its most recently used entries past n MiB (10240)
    \\  ZRUST_CACHE_VERBOSE=1          print how many object files came from the object cache (any other value that
    \\                                 is not empty too: the shim decides where the line goes)
    \\
;

/// Turns LLVM's verifier on. Invalid IR is a bug in the lowering that LLVM's later stages would crash on or miscompile,
/// but every test program is compiled with the check, and in a build it costs a pass over every module for nothing.
const verify_env = "ZRUST_VERIFY_IR";

/// What `ZRUST_VERIFY_IR` asks for.
const Verify = enum {
    off,
    /// The module, before the pipeline.
    module,
    /// The module before the pipeline and after each of its passes.
    each,
};

/// What `ZRUST_VERIFY_IR` says: unset or empty is off, `1` is the module, `each` every pass too, anything else is a
/// mistake worth stopping for, since a misspelled value would otherwise silently leave the check off.
fn verifyRequested(value: ?[]const u8) error{InvalidValue}!Verify {
    const set = value orelse return .off;
    if (set.len == 0) return .off;
    if (std.mem.eql(u8, set, "1")) return .module;
    if (std.mem.eql(u8, set, "each")) return .each;
    return error.InvalidValue;
}

/// Prints how the object cache did: what `scripts/bench_tokio_incremental.py` counts.
const cache_verbose_env = "ZRUST_CACHE_VERBOSE";

/// The object cache of this process (`ZRUST_OBJECT_CACHE`), shared by its threads.
var cache: ?object_cache.Cache = null;
/// Whether the cache keeps every object, or only those of modules that go straight to LLVM (`goesToLlvm`): what zjit
/// would report of a module (`ZRUST_ZJIT_VERBOSE`) is not in its object.
var cache_everything = true;
/// Whether a `DYLD_` variable is set, which can change which LLVM loading maps: the LLVM salt is then never recalled.
var dyld_environment = false;

/// What `--threads` says: a count of at least one. The shim passes what rustc's jobserver let it have.
fn threadCount(text: []const u8) error{InvalidValue}!usize {
    const count = std.fmt.parseInt(usize, text, 10) catch return error.InvalidValue;
    if (count == 0) return error.InvalidValue;
    return count;
}

test threadCount {
    try std.testing.expectEqual(1, try threadCount("1"));
    try std.testing.expectEqual(12, try threadCount("12"));
    try std.testing.expectError(error.InvalidValue, threadCount("0"));
    try std.testing.expectError(error.InvalidValue, threadCount(""));
    try std.testing.expectError(error.InvalidValue, threadCount("-1"));
    try std.testing.expectError(error.InvalidValue, threadCount("four"));
}

test verifyRequested {
    try std.testing.expectEqual(.off, try verifyRequested(null));
    try std.testing.expectEqual(.off, try verifyRequested(""));
    try std.testing.expectEqual(.module, try verifyRequested("1"));
    try std.testing.expectEqual(.each, try verifyRequested("each"));
    try std.testing.expectError(error.InvalidValue, verifyRequested("yes"));
    try std.testing.expectError(error.InvalidValue, verifyRequested("Each"));
    try std.testing.expectError(error.InvalidValue, verifyRequested("0"));
}

/// One module on its way through the code generator, and what came of it.
const Unit = struct {
    in: []const u8,
    /// Null when the module is only checked.
    out: ?[]const u8,
    /// The module itself under `--stdin`, owned by the general-purpose allocator; null to read the file `in`.
    data: ?[]u8 = null,
    result: Result = .compiled,

    const Result = union(enum) {
        compiled,
        /// Compiled by zjit, as `ZRUST_ZJIT_VERBOSE` reports.
        zjit,
        /// Compiled by LLVM after zjit refused it.
        fallback: Fallback,
        /// What `--check` says of a module that passed.
        checked: []const u8,
        /// Why the module was not compiled.
        failed: []const u8,
        out_of_memory,
    };

    const Fallback = struct {
        /// The first refusal, with its place.
        reason: []const u8,
        /// Every refusal, a line or two each (`zjit.describeRefusals`); empty unless `ZRUST_ZJIT_VERBOSE=2`.
        details: []const u8,
    };
};

/// What `ZRUST_ZJIT_VERBOSE` asks to be told.
const Verbosity = enum {
    quiet,
    /// Which code generator took each module, and the first refusal of each one zjit refused.
    units,
    /// That, and every refusal of those modules.
    refusals,

    /// The values that turn it on; anything else, unset included, leaves it quiet.
    const units_value = "1";
    const refusals_value = "2";

    fn of(value: ?[]const u8) Verbosity {
        const given = value orelse return .quiet;
        if (std.mem.eql(u8, given, units_value)) return .units;
        if (std.mem.eql(u8, given, refusals_value)) return .refusals;
        return .quiet;
    }
};

test Verbosity {
    try std.testing.expectEqual(Verbosity.quiet, Verbosity.of(null));
    try std.testing.expectEqual(Verbosity.quiet, Verbosity.of("0"));
    try std.testing.expectEqual(Verbosity.units, Verbosity.of("1"));
    try std.testing.expectEqual(Verbosity.refusals, Verbosity.of("2"));
}

test {
    // The tests of the zjit lowering's own helpers.
    _ = zjit;
    _ = atomics;
    _ = atomics_native;
    // The program's side of the LLVM half; the half itself has its own tests (`codegen_llvm.zig`).
    _ = llvm_library;
    _ = @import("codegen/llvm_abi.zig");
}

pub const panic = std.debug.FullPanic(codegen.panicNamingModule);

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    backend_audit.current.enabled = std.mem.eql(u8, init.environ_map.get("ZRUST_BACKEND_AUDIT") orelse "", "1");
    defer backend_audit.current.report();

    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;

    var check = false;
    var from_stdin = false;
    var helpers: ?[]const u8 = null;
    var helpers_from: ?[]const u8 = null;
    var inputs: []const []const u8 = &.{};
    var outputs: []const []const u8 = &.{};
    var options: codegen.Options = .{};
    // Null leaves the pool of the process as it is: a thread per core.
    var threads: ?usize = null;
    var threads_max: ?usize = null;
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.mem.eql(u8, arg, "--version")) {
            // Asked of the LLVM that is loaded, not of the headers: this is the LLVM that will actually generate code.
            // A `zrust-codegen` whose LLVM half is missing has no version to print, and says what is missing.
            const llvm_version = llvm_library.llvmVersion(init.io) catch {
                std.debug.print("zrust-codegen: {s}\n", .{llvm_library.whyUnavailable()});
                return 1;
            };
            try out.print(
                "zrust-codegen {s} (LLVM {d}.{d}.{d})\n",
                .{ build_options.version, llvm_version.major, llvm_version.minor, llvm_version.patch },
            );
            try out.flush();
            return 0;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            try out.flush();
            return 0;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--helpers")) {
            at += 1;
            if (at >= args.len) {
                std.debug.print("zrust-codegen: --helpers takes a file\n{s}", .{usage});
                return 2;
            }
            helpers = args[at];
        } else if (std.mem.eql(u8, arg, "--helpers-from")) {
            at += 1;
            if (at >= args.len) {
                std.debug.print("zrust-codegen: --helpers-from takes a file\n{s}", .{usage});
                return 2;
            }
            helpers_from = args[at];
        } else if (std.mem.eql(u8, arg, "--stdin")) {
            from_stdin = true;
        } else if (std.mem.eql(u8, arg, "--in")) {
            inputs = files(args, &at);
        } else if (std.mem.eql(u8, arg, "--out")) {
            outputs = files(args, &at);
        } else if (std.mem.eql(u8, arg, "--threads")) {
            at += 1;
            const text = if (at < args.len) args[at] else "";
            threads = threadCount(text) catch {
                std.debug.print("zrust-codegen: --threads takes a count of at least 1, not `{s}`\n{s}", .{ text, usage });
                return 2;
            };
        } else if (std.mem.eql(u8, arg, "--threads-max")) {
            at += 1;
            const text = if (at < args.len) args[at] else "";
            threads_max = threadCount(text) catch {
                std.debug.print("zrust-codegen: --threads-max takes a count of at least 1, not `{s}`\n{s}", .{ text, usage });
                return 2;
            };
        } else if (std.mem.startsWith(u8, arg, "--emit=")) {
            const kind = arg["--emit=".len..];
            options.output = std.meta.stringToEnum(codegen.Output, kind) orelse {
                std.debug.print("zrust-codegen: unknown output kind `{s}`\n{s}", .{ kind, usage });
                return 2;
            };
        } else {
            std.debug.print("zrust-codegen: unknown argument `{s}`\n{s}", .{ arg, usage });
            return 2;
        }
    }

    if (check) helpers = null;
    atomics.enabled = helpers != null;
    if (threads_max) |most| if (!from_stdin or threads == null or most < threads.?) {
        std.debug.print("zrust-codegen: --threads-max goes with --stdin and a --threads of at most its count\n{s}", .{usage});
        return 2;
    };

    const verify = verifyRequested(init.environ_map.get(verify_env)) catch {
        std.debug.print("zrust-codegen: {s} is `{s}`; set it to 1 or each, or leave it empty\n", .{ verify_env, init.environ_map.get(verify_env).? });
        return 2;
    };
    options.verify = verify != .off;
    options.verify_each = verify == .each;

    const backend_name = init.environ_map.get("ZRUST_BACKEND") orelse "auto";
    const strict_debug = std.mem.eql(u8, backend_name, "zjit-debug");
    if (strict_debug) llvm_library.disableForStrictDebug();
    options.backend = if (strict_debug) .zjit else std.meta.stringToEnum(codegen.Backend, backend_name) orelse {
        std.debug.print("zrust-codegen: ZRUST_BACKEND is `{s}`, and is one of auto, llvm, zjit and zjit-debug\n", .{backend_name});
        return 2;
    };
    const verbosity: Verbosity = .of(init.environ_map.get("ZRUST_ZJIT_VERBOSE"));
    const verbose = verbosity != .quiet;
    cache_everything = !verbose;
    options.report = verbosity == .refusals;
    // `1` or a file the shim appends the line to: either way the shim reads it from stderr.
    const cache_verbose = if (init.environ_map.get(cache_verbose_env)) |value| value.len > 0 else false;
    if (!check) if (init.environ_map.get(object_cache.dir_env)) |cache_path| if (cache_path.len > 0) {
        const max_bytes = object_cache.maxBytes(init.environ_map.get(object_cache.max_env)) catch {
            std.debug.print("zrust-codegen: {s} is `{s}`; set it to a number of MiB of at least 1\n", .{ object_cache.max_env, init.environ_map.get(object_cache.max_env).? });
            return 2;
        };
        for (init.environ_map.keys()) |name| {
            if (std.mem.startsWith(u8, name, "DYLD_")) dyld_environment = true;
        }
        // Auto defers the provider-specific part until a unit actually needs LLVM.
        if (object_cache.Cache.open(init.io, cache_path, undefined, max_bytes)) |opened| {
            var open = opened;
            if (try cacheSalt(init.arena.allocator(), init.io, options, &open)) |process_salt| {
                open.salt = process_salt;
                cache = open;
            } else {
                open.close(init.io);
                std.debug.print("zrust-codegen: warning: {s} is not used: {s}\n", .{ object_cache.dir_env, llvm_library.whyUnavailable() });
            }
        }
    };
    defer if (cache) |*open| open.close(init.io);

    if (inputs.len == 0) {
        std.debug.print("zrust-codegen: no input modules\n{s}", .{usage});
        return 2;
    }
    if (!check and outputs.len != inputs.len) {
        std.debug.print("zrust-codegen: compiling takes one --out file for each --in module\n{s}", .{usage});
        return 2;
    }

    // What the units have to say outlives them, in the arena of the process, which any thread may allocate from.
    const results = init.arena.allocator();
    const units = try results.alloc(Unit, inputs.len);
    backend_audit.current.units = units.len;
    for (units, inputs, 0..) |*unit, in, index| unit.* = .{ .in = in, .out = if (check) null else outputs[index] };

    // LLVM is not loaded yet, and may never be. An LLVM built without threads compiles its modules one at a time all
    // the same: `llvm_library` lets one thread into it at a time.
    const wanted = threads orelse std.Thread.getCpuCount() catch 1;
    const workers = @min(wanted, units.len);
    // The pool of the standard library has a thread for each core but this one; `--threads` makes one of its size.
    const pool_size = threads_max orelse threads;
    var limited: ?std.Io.Threaded = if (pool_size) |count| .init(init.gpa, .{ .async_limit = .limited(count - 1) }) else null;
    defer if (limited) |*pool| pool.deinit();
    const io = if (limited) |*pool| pool.io() else init.io;
    if (from_stdin) {
        const most = @max(workers, @min(threads_max orelse 0, units.len));
        if (try stream(init.gpa, results, io, units, workers, most, options)) |reason| {
            std.debug.print("zrust-codegen: {s}\n", .{reason});
            return 1;
        }
    } else {
        var queue: Queue = .{ .units = units, .order = try largestFirst(results, io, units) };
        var group: std.Io.Group = .init;
        for (1..workers) |_| group.async(io, work, .{ init.gpa, results, io, &queue, options });
        work(init.gpa, results, io, &queue, options);
        try group.await(io);
    }

    var failed = false;
    if (helpers) |path| if (helpers_from) |previous| {
        _ = addHelpersOf(io, previous) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.Unavailable => {
                std.debug.print("zrust-codegen: {s}\n", .{llvm_library.whyUnavailable()});
                return 1;
            },
            error.Unreadable => {
                std.debug.print("zrust-codegen: cannot read the helpers in {s}\n", .{previous});
                return 1;
            },
        };
        // No module decoded now told what the helpers are for, so none needs a helper the earlier object lacks.
        if (!atomics.registry.hasTarget()) std.Io.Dir.cwd().copyFile(previous, std.Io.Dir.cwd(), path, io, .{}) catch |err| {
            std.debug.print("zrust-codegen: cannot copy {s} to {s}: {s}\n", .{ previous, path, @errorName(err) });
            return 1;
        };
    };
    if (helpers) |path| if (!atomics.registry.empty() and atomics.registry.hasTarget()) {
        var diagnostic: zrmir.Diagnostic = .{};
        object_cache.unlinkOutput(io, path);
        writeAtomicHelpers(results, io, path, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.CodegenFailed => {
                std.debug.print("zrust-codegen: {s}: {s}\n", .{ path, diagnostic.message });
                failed = true;
            },
        };
    };

    if (cache) |*open| {
        if (cache_verbose) std.debug.print("zrust-codegen: object cache: {d} hits, {d} misses\n", .{ open.hits.load(.monotonic), open.misses.load(.monotonic) });
        if (open.stored.load(.monotonic) > 0) try open.trimIfDue(init.io, init.gpa);
    }

    // In the order the modules were given, whichever finished first: the output of a build must not depend on timing.
    for (units) |*unit| switch (unit.result) {
        .compiled => {},
        .zjit => if (verbose) std.debug.print("zrust-codegen: {s}: zjit\n", .{unit.in}),
        .fallback => |fallback| if (verbose) {
            std.debug.print("zrust-codegen: {s}: LLVM, zjit refused it: {s}\n", .{ unit.in, fallback.reason });
            var lines = std.mem.splitScalar(u8, fallback.details, '\n');
            while (lines.next()) |line| if (line.len != 0) std.debug.print("zrust-codegen: {s}: {s}\n", .{ unit.in, line });
        },
        .checked => |summary| try out.print("{s}\n", .{summary}),
        .failed => |reason| {
            std.debug.print("zrust-codegen: {s}\n", .{reason});
            failed = true;
        },
        .out_of_memory => {
            std.debug.print("zrust-codegen: {s}: out of memory\n", .{unit.in});
            failed = true;
        },
    };
    try out.flush();
    backend_audit.current.success = !failed;
    return @intFromBool(failed);
}

/// Prefer native leaf helper object emission for a supported whole set; otherwise retain the existing LLVM path.
fn writeAtomicHelpers(arena: std.mem.Allocator, io: std.Io, path: []const u8, diagnostic: *zrmir.Diagnostic) codegen.Error!void {
    const used = atomics.registry.snapshot();
    if (try atomics_native.write(arena, io, &atomics.registry.target, &used, path, diagnostic)) return;
    return llvm_library.writeHelpers(arena, io, &atomics.registry, path, diagnostic);
}

/// The file names that follow the option at `at.*`, up to the next option. Leaves `at.*` on the last of them.
fn files(args: []const []const u8, at: *usize) []const []const u8 {
    const first = at.* + 1;
    while (at.* + 1 < args.len and !std.mem.startsWith(u8, args[at.* + 1], "--")) at.* += 1;
    return args[first .. at.* + 1];
}

/// The modules still to start, for every thread to take the next of as soon as it is free: a thread never waits for
/// another to hand it work, so as many modules are compiled at a time as there are threads.
const Queue = struct {
    units: []Unit,
    /// Indices into `units`, in the order to start them.
    order: []const usize,
    next: std.atomic.Value(usize) = .init(0),
};

fn work(gpa: std.mem.Allocator, results: std.mem.Allocator, io: std.Io, queue: *Queue, options: codegen.Options) void {
    while (true) {
        const at = queue.next.fetchAdd(1, .monotonic);
        if (at >= queue.order.len) return;
        run(gpa, results, io, &queue.units[queue.order[at]], options);
    }
}

/// The threads past `--threads` a crate may get while it compiles (`--threads-max`): there are as many workers as the
/// most it may get, and a permit for each module compiled at a time.
const Grants = struct {
    permits: std.Io.Semaphore,
    /// Modules no worker has taken yet. At zero no more threads are wanted.
    waiting: std.atomic.Value(usize),
};

/// Under `--stdin`: this thread reads the modules as they come and `workers` threads compile each as soon as it has
/// arrived, so the code generator works while the shim is still encoding the rest of the crate. With `most` above
/// `workers`, what follows the modules grants more (`Grants`). Returns why the input was cut short, if it was; the units
/// read until then are compiled and reported anyway.
fn stream(
    gpa: std.mem.Allocator,
    results: std.mem.Allocator,
    io: std.Io,
    units: []Unit,
    workers: usize,
    most: usize,
    options: codegen.Options,
) !?[]const u8 {
    const ready_buffer = try results.alloc(usize, units.len);
    var ready: std.Io.Queue(usize) = .init(ready_buffer);
    var grants: Grants = .{ .permits = .{ .permits = workers }, .waiting = .init(units.len) };
    const growing: ?*Grants = if (most > workers and builtin.os.tag != .windows) &grants else null;
    var group: std.Io.Group = .init;
    // Concurrent, not async: a worker blocks on the queue, and one run in place of this thread would wait for input
    // this thread never gets to read.
    for (0..if (growing != null) most else workers) |_| try group.concurrent(io, streamWork, .{ gpa, results, io, &ready, units, options, growing });

    var buffer: [stdin_buffer_len]u8 = undefined;
    var stdin = std.Io.File.stdin().readerStreaming(io, &buffer);
    const reader = &stdin.interface;
    var failure: ?[]const u8 = null;
    for (units, 0..) |*unit, index| {
        const len = reader.takeInt(u64, .little) catch |err| {
            failure = try std.fmt.allocPrint(results, "the standard input ends before module {d} of {d} ({s}): {s}", .{ index + 1, units.len, unit.in, @errorName(err) });
            break;
        };
        unit.data = reader.readAllocAll(gpa, @intCast(len)) catch |err| {
            failure = try std.fmt.allocPrint(results, "the standard input ends in module {d} of {d} ({s}): {s}", .{ index + 1, units.len, unit.in, @errorName(err) });
            break;
        };
        ready.putOneUncancelable(io, index) catch unreachable;
    }
    ready.close(io);
    var granter: ?std.Thread = null;
    if (growing) |more| if (failure == null) {
        // The grants that came with the last module are read already.
        var left = most - workers;
        const early = @min(reader.bufferedLen(), left);
        reader.toss(early);
        for (0..early) |_| more.permits.post(io);
        left -= early;
        // Without a thread to read the rest the crate keeps the threads it has, which is slower and no less right.
        if (left > 0) granter = std.Thread.spawn(.{}, takeGrants, .{ io, more, left }) catch null;
    };
    try group.await(io);
    if (granter) |thread| {
        grants.waiting.store(0, .release);
        thread.join();
    }
    return failure;
}

/// Reads the grants that follow the modules, a byte each, until `left` came or no module waits for a thread; then
/// closes the standard input, which tells the shim to give back the tokens it was still asking for.
fn takeGrants(io: std.Io, grants: *Grants, left: usize) void {
    defer _ = std.c.close(0);
    var remaining = left;
    while (remaining > 0 and grants.waiting.load(.acquire) > 0) {
        // Polled, not read blocking: the thread has to see within a moment that no module waits any more.
        var fds = [1]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
        const found = std.c.poll(&fds, 1, 10);
        if (found == 0 or std.c.errno(found) == .INTR) continue;
        var byte: [1]u8 = undefined;
        if (found < 0 or std.c.read(0, &byte, 1) != 1) return;
        grants.permits.post(io);
        remaining -= 1;
    }
}

/// How much of the standard input is read at a time.
const stdin_buffer_len = 1 << 16;

fn streamWork(
    gpa: std.mem.Allocator,
    results: std.mem.Allocator,
    io: std.Io,
    ready: *std.Io.Queue(usize),
    units: []Unit,
    options: codegen.Options,
    grants: ?*Grants,
) void {
    while (true) {
        if (grants) |more| more.permits.waitUncancelable(io);
        const index = ready.getOneUncancelable(io) catch {
            if (grants) |more| more.permits.post(io);
            return;
        };
        if (grants) |more| _ = more.waiting.fetchSub(1, .release);
        const unit = &units[index];
        run(gpa, results, io, unit, options);
        if (unit.data) |data| gpa.free(data);
        unit.data = null;
        if (grants) |more| more.permits.post(io);
    }
}

/// The units by the size of their modules, the largest first: a large module started last would leave the other
/// threads idle while it finishes. A file that cannot be read counts as empty; reading it reports why.
fn largestFirst(allocator: std.mem.Allocator, io: std.Io, units: []const Unit) error{OutOfMemory}![]const usize {
    const sizes = try allocator.alloc(u64, units.len);
    const order = try allocator.alloc(usize, units.len);
    for (units, sizes, order, 0..) |unit, *size, *index, at| {
        size.* = if (std.Io.Dir.cwd().statFile(io, unit.in, .{})) |stat| stat.size else |_| 0;
        index.* = at;
    }
    std.mem.sort(usize, order, sizes, struct {
        fn larger(by: []const u64, a: usize, b: usize) bool {
            return by[a] > by[b];
        }
    }.larger);
    return order;
}

fn run(gpa: std.mem.Allocator, results: std.mem.Allocator, io: std.Io, unit: *Unit, options: codegen.Options) void {
    unit.result = process(gpa, results, io, unit, options) catch .out_of_memory;
}

fn process(
    gpa: std.mem.Allocator,
    results: std.mem.Allocator,
    io: std.Io,
    unit: *const Unit,
    options: codegen.Options,
) error{OutOfMemory}!Unit.Result {
    codegen.compiling = unit.in;
    defer codegen.compiling = null;
    // A module and its source are dead weight once it is dealt with, and a crate has many of them.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = if (unit.data) |data| data else std.Io.Dir.cwd().readFileAlloc(io, unit.in, arena, .unlimited) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(results, "cannot read {s}: {s}", .{ unit.in, @errorName(err) }) };
    };

    // A module that is LLVM's from the start is decoded by the LLVM half alone, not here as well.
    const straight_to_llvm = unit.out != null and goesToLlvm(arena, options, input);

    // The object of a module compiled before is copied from the cache, before the module is even decoded.
    var cache_key: ?object_cache.Key = lookup: {
        const out_path = unit.out orelse break :lookup null;
        const open = if (cache) |*open| open else break :lookup null;
        if (!cache_everything and !straight_to_llvm) break :lookup null;
        const salt = if (options.backend == .auto and straight_to_llvm)
            autoLlvmSalt(io, open) orelse break :lookup null
        else
            open.salt;
        const module_key = object_cache.key(&salt, input);
        if (open.fetch(io, &module_key, out_path)) {
            const recovered = recovered: {
                fetchedHelpers(arena, io, input, out_path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Unavailable => {
                        // A strict native cache can exist without LLVM. If an unsupported object format
                        // still needs LLVM inspection, recompile this unit, as a cold strict build would.
                        if (!straight_to_llvm) break :recovered false;
                        return .{ .failed = try std.fmt.allocPrint(results, "{s}: {s}", .{ unit.in, llvm_library.whyUnavailable() }) };
                    },
                    error.Unreadable => break :recovered straight_to_llvm,
                };
                break :recovered true;
            };
            if (recovered) {
                backend_audit.current.record(.cache);
                return .compiled;
            }
            open.rejectHit();
        }
        break :lookup module_key;
    };

    // A unit zjit refused or left before goes straight to its LLVM entry: lowering it natively again would only be
    // refused again, and that turn is the expensive part of a warm fallback hit. Never under ZRUST_ZJIT_VERBOSE, whose
    // report of the refusal needs that turn (`cache_key` is null for these units then).
    const auto_fallback = !straight_to_llvm and options.backend == .auto and cache_key != null;
    const known_llvm = auto_fallback and cache.?.marked(io, &object_cache.llvmMarkKey(&cache.?.salt, input));

    var diagnostic: zrmir.Diagnostic = .{};
    const result: Unit.Result = if (straight_to_llvm or known_llvm) .compiled else zjit_turn: {
        // The decoded module and what zjit makes of it are freed before LLVM starts on a module zjit left or refused:
        // the LLVM half decodes the module for itself.
        var decoded_state: std.heap.ArenaAllocator = .init(gpa);
        defer decoded_state.deinit();
        const decoded = decoded_state.allocator();

        // Only a check proves the file canonical; a build needs the module, not that proof.
        const read = if (unit.out == null) &zrmir.check else &zrmir.load;
        const module = read(decoded, input, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Malformed => return .{ .failed = try describe(results, unit, &diagnostic) },
        };
        // The helpers are compiled for the crate's target, which neither a module whose object comes from the cache
        // nor one that is LLVM's from the start is decoded here to tell. Neither needs a helper: only what zjit
        // compiles calls them, and zjit compiles what is decoded here.
        if (atomics.enabled and !atomics.registry.hasTarget()) try atomics.registry.noteTarget(&module);
        const out_path = unit.out orelse return .{
            .checked = try std.fmt.allocPrint(results, "ok {s}: {d} functions, {d} statics, {d} types, {d} allocs", .{
                unit.in,
                module.functions.len,
                module.statics.len,
                module.types.len,
                module.allocs.len,
            }),
        };
        object_cache.unlinkOutput(io, out_path);
        const attempt = compile.withZjit(decoded, io, &module, out_path, options, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.CodegenFailed => return .{ .failed = try describe(results, unit, &diagnostic) },
        };
        switch (attempt) {
            .compiled => {
                backend_audit.current.record(.native);
                if (cache_everything) if (cache_key) |*module_key| cache.?.store(io, module_key, out_path);
                return .zjit;
            },
            .left => break :zjit_turn .compiled,
            .refused => |refusal| break :zjit_turn .{ .fallback = .{
                .reason = try results.dupe(u8, refusal.reason),
                .details = try zjit.describeRefusals(results, refusal.refusals),
            } },
        }
    };

    const out_path = unit.out.?;
    if (auto_fallback) {
        // A refused native unit is now known to be an LLVM unit. LLVM objects
        // cannot reference the synthetic native atomic helpers.
        const open = &cache.?;
        if (!known_llvm) open.mark(io, &object_cache.llvmMarkKey(&open.salt, input));
        cache_key = null;
        if (autoLlvmSalt(io, open)) |salt| {
            const key = object_cache.key(&salt, input);
            if (open.fetchFallback(io, &key, out_path)) {
                backend_audit.current.record(.cache);
                return .compiled;
            }
            cache_key = key;
        }
    }
    object_cache.unlinkOutput(io, out_path);
    llvm_library.compile(arena, io, unit.in, input, out_path, options, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CodegenFailed => return .{ .failed = try describe(results, unit, &diagnostic) },
    };
    // Under ZRUST_ZJIT_VERBOSE, only what LLVM compiled without zjit's refusal: a module zjit compiled or refused
    // would not be reported on when it comes from the cache.
    if (result == .compiled or cache_everything) if (cache_key) |*module_key| cache.?.store(io, module_key, out_path);
    return result;
}

/// Keep the existing object reader for unsupported formats. Malformed recognized Mach-O tables fail
/// closed; never merge an incomplete result into the process registry.
fn addHelpersOf(io: std.Io, path: []const u8) error{ OutOfMemory, Unreadable, Unavailable }!usize {
    if (try atomic_symbols_macho.add(io, &atomics.registry, path)) |found| return found;
    return llvm_library.addHelpersOf(io, &atomics.registry, path);
}

/// What an object from the cache means for the helpers of the crate (`--helpers`): those it calls are written as if
/// its module had been compiled now, for the target its module names.
fn fetchedHelpers(
    arena: std.mem.Allocator,
    io: std.Io,
    input: []const u8,
    out_path: []const u8,
) error{ OutOfMemory, Unavailable, Unreadable }!void {
    if (!atomics.enabled) return;
    const found = try addHelpersOf(io, out_path);
    if (found == 0 or atomics.registry.hasTarget()) return;
    var diagnostic: zrmir.Diagnostic = .{};
    const module = zrmir.load(arena, input, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return,
    };
    try atomics.registry.noteTarget(&module);
}

/// Whether the module is LLVM's from the start, with no turn for zjit (`compile.withZjit`), as far as can be told
/// without decoding it. Such a module is handed to the LLVM half as it came, and under `ZRUST_ZJIT_VERBOSE` the object
/// cache is used for those modules alone, so that what zjit compiles is decided exactly as without the cache. A module
/// whose optimization level cannot be read is decoded, and not cached then.
fn goesToLlvm(arena: std.mem.Allocator, options: codegen.Options, input: []const u8) bool {
    return switch (options.backend) {
        .llvm => true,
        .zjit => false,
        .auto => options.output != .obj or (optLevelOf(arena, input) orelse return false) != .none,
    };
}

/// The optimization level a module names, read from its start in either form. Null when it is not found there, or is
/// none this program knows: decoding the module says what is wrong with it.
fn optLevelOf(arena: std.mem.Allocator, input: []const u8) ?zrmir.schema.OptLevel {
    if (zrmir.binary.isBinary(input)) return zrmir.binary.optLevel(arena, input);
    return std.meta.stringToEnum(zrmir.schema.OptLevel, object_cache.peekOptLevel(input) orelse return null);
}

test goesToLlvm {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const unoptimized = "{\"magic\":\"ZRMIR\",\"opt_level\":\"none\"}";
    const optimized = "{\"magic\":\"ZRMIR\",\"opt_level\":\"more\"}";
    try std.testing.expect(goesToLlvm(arena, .{ .backend = .llvm }, unoptimized));
    try std.testing.expect(!goesToLlvm(arena, .{ .backend = .zjit }, optimized));
    try std.testing.expect(!goesToLlvm(arena, .{ .backend = .auto }, unoptimized));
    try std.testing.expect(goesToLlvm(arena, .{ .backend = .auto }, optimized));
    try std.testing.expect(goesToLlvm(arena, .{ .backend = .auto, .output = .@"llvm-ir" }, unoptimized));
    try std.testing.expect(!goesToLlvm(arena, .{ .backend = .auto }, "{\"magic\":\"ZRMIR\"}"));
    // A level nobody knows is for the decoder to refuse, here, where the refusal is reported as before.
    try std.testing.expect(!goesToLlvm(arena, .{ .backend = .auto }, "{\"magic\":\"ZRMIR\",\"opt_level\":\"most\"}"));
    // The binary form of a build is read too; `zrmir/tests.zig` proves `binary.optLevel` on whole modules.
    try std.testing.expect(!goesToLlvm(arena, .{ .backend = .auto }, zrmir.binary.magic));
    try std.testing.expect(goesToLlvm(arena, .{ .backend = .llvm }, zrmir.binary.magic));
}

/// The identity outside each module. Strict native objects depend on the executable and output capability.
/// Auto starts with a separate executable key. Explicit LLVM requires the provider immediately.
fn cacheSalt(arena: std.mem.Allocator, io: std.Io, options: codegen.Options, open: *object_cache.Cache) !?object_cache.Digest {
    // A zjit object that calls the crate's atomic helpers cannot stand alone without --helpers.
    const output = if (atomics.enabled and options.output == .obj and options.backend != .llvm)
        "obj+helpers"
    else
        @tagName(options.output);
    const path = try std.process.executablePathAlloc(io, arena);
    var question: object_cache.Question = .init("process-salt-1");
    question.part(@tagName(options.backend));
    question.part(output);
    var depends: Depends = .{};
    try depends.add(arena, io, &question, path, .required);
    const foreseen = if (options.backend == .llvm) try foreseeLlvm(arena, io, &question, &depends) else null;
    const memo = question.final();
    if (depends.usable) if (open.recall(io, &memo)) |known| return known;

    const program = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    const computed = switch (options.backend) {
        .zjit => object_cache.nativeSalt(program, output),
        .auto => object_cache.autoNativeSalt(program, output),
        .llvm => try llvmSalt(arena, io, program, "llvm", output) orelse return null,
    };
    if (foreseen == null or confirmed(arena, io, foreseen.?)) depends.remember(io, open, &memo, &computed);
    return computed;
}

var auto_salt_lock: std.Io.Mutex = .init;
var auto_salt: ?object_cache.Digest = null;

/// One executable and output capability per process. The native digest covers
/// both, so a worker need not reread the executable when adding the LLVM identity.
fn autoLlvmSalt(io: std.Io, open: *object_cache.Cache) ?object_cache.Digest {
    auto_salt_lock.lockUncancelable(io);
    defer auto_salt_lock.unlock(io);
    if (auto_salt == null) {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        auto_salt = autoLlvmSaltOf(arena.allocator(), io, open) catch null;
    }
    return auto_salt;
}

fn autoLlvmSaltOf(arena: std.mem.Allocator, io: std.Io, open: *object_cache.Cache) !?object_cache.Digest {
    var question: object_cache.Question = .init("auto-llvm-salt-1");
    question.part(&open.salt);
    var depends: Depends = .{};
    const foreseen = try foreseeLlvm(arena, io, &question, &depends);
    const memo = question.final();
    // The point of the memo: a warm fallback hit needs this salt, and loading LLVM for it costs more than the hit.
    if (depends.usable) if (open.recall(io, &memo)) |known| return known;
    const computed = try llvmSalt(arena, io, &open.salt, "auto-llvm-1", "provider") orelse return null;
    if (foreseen != null and confirmed(arena, io, foreseen.?)) depends.remember(io, open, &memo, &computed);
    return computed;
}

fn llvmSalt(arena: std.mem.Allocator, io: std.Io, program: []const u8, backend: []const u8, output: []const u8) !?object_cache.Digest {
    const cwd = std.Io.Dir.cwd();
    const loaded = llvm_library.get(io) catch return null;
    const llvm_version = llvm_library.llvmVersion(io) catch return null;
    const library = try cwd.readFileAlloc(io, loaded.path, arena, .unlimited);
    const version = try std.fmt.allocPrint(arena, "{d}.{d}.{d}", .{ llvm_version.major, llvm_version.minor, llvm_version.patch });
    return object_cache.salt(program, library, version, backend, output);
}

/// The files a salt is computed from, stamped when its memo is looked up. The salt is remembered only if none of them
/// changed while it was computed, nor too recently for a stat to tell (`Stamp.settled`).
const Depends = struct {
    paths: std.ArrayList([]const u8) = .empty,
    stamps: std.ArrayList(?object_cache.Stamp) = .empty,
    usable: bool = true,

    const Presence = enum { required, either };

    fn add(depends: *Depends, arena: std.mem.Allocator, io: std.Io, question: *object_cache.Question, path: []const u8, presence: Presence) !void {
        const stamp = object_cache.Stamp.of(io, path);
        if (stamp == null and presence == .required) depends.usable = false;
        question.file(path, stamp);
        try depends.paths.append(arena, path);
        try depends.stamps.append(arena, stamp);
    }

    fn remember(depends: *const Depends, io: std.Io, open: *object_cache.Cache, memo: *const object_cache.Key, salt: *const object_cache.Digest) void {
        if (!depends.usable) return;
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        for (depends.paths.items, depends.stamps.items) |path, before| {
            const after = object_cache.Stamp.of(io, path);
            if (!std.meta.eql(before, after)) return;
            if (after) |stamp| if (!stamp.settled(now)) return;
        }
        open.remember(io, memo, salt);
    }
};

/// Adds to `question` the files that decide what loading LLVM would map (`llvm_library.foresee`). Where they cannot be
/// told without loading, the memo is not used.
fn foreseeLlvm(arena: std.mem.Allocator, io: std.Io, question: *object_cache.Question, depends: *Depends) !?llvm_library.Foreseen {
    const foreseen = if (dyld_environment) null else try llvm_library.foresee(arena, io);
    const known = foreseen orelse {
        depends.usable = false;
        return null;
    };
    try depends.add(arena, io, question, known.library, .required);
    for (known.tried) |path| try depends.add(arena, io, question, path, .either);
    return known;
}

/// Whether the files `foresee` named are those the loaded LLVM mapped. A search this program worked out wrong is then
/// never remembered.
fn confirmed(arena: std.mem.Allocator, io: std.Io, foreseen: llvm_library.Foreseen) bool {
    if (comptime builtin.os.tag != .macos) return false;
    const images = dyld.loadedImages(arena) catch return false;
    for (foreseen.found) |path| {
        const expected = object_cache.Stamp.of(io, path) orelse return false;
        const mapped = for (images) |image| {
            if (!std.mem.eql(u8, std.fs.path.basename(image), std.fs.path.basename(path))) continue;
            if (std.meta.eql(object_cache.Stamp.of(io, image), expected)) break true;
        } else false;
        if (!mapped) return false;
    }
    return true;
}

const dyld = struct {
    extern "c" fn _dyld_image_count() u32;
    extern "c" fn _dyld_get_image_name(index: u32) ?[*:0]const u8;

    fn loadedImages(arena: std.mem.Allocator) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        for (0.._dyld_image_count()) |index| {
            const name = _dyld_get_image_name(@intCast(index)) orelse continue;
            try names.append(arena, try arena.dupe(u8, std.mem.span(name)));
        }
        return names.items;
    }
};

test {
    _ = object_cache;
}

/// The diagnostic of a unit, copied out of the arena that dies with it.
fn describe(results: std.mem.Allocator, unit: *const Unit, diagnostic: *const zrmir.Diagnostic) ![]const u8 {
    return std.fmt.allocPrint(results, "{s}: {s}", .{ unit.in, diagnostic.message });
}
