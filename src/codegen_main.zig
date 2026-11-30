const std = @import("std");
const build_options = @import("build_options");
const llvm = @import("llvm_c");
const codegen = @import("codegen.zig");
const zrmir = @import("zrmir.zig");
const object_cache = @import("object_cache.zig");
const zjit = @import("codegen/zjit.zig");

const usage =
    \\usage: zrust-codegen --in <file.zrmir>... --out <file>... [--emit=obj|llvm-ir] [--threads <n>]
    \\       zrust-codegen --check --in <file.zrmir>...
    \\       zrust-codegen --version
    \\
    \\  --in       the ZRMIR modules to compile, one codegen unit each
    \\  --out      where to write the results: one file for each module, in the same order
    \\  --emit     what to write: object files (the default) or the LLVM IR as text
    \\  --check    decode and validate the modules, generate nothing
    \\  --threads  how many modules to deal with at a time, this thread included (the default: one per core)
    \\
    \\The modules are dealt with in parallel. The target, the CPU and the optimization level are the ones each
    \\module names.
    \\
    \\Environment:
    \\  ZRUST_VERIFY_IR=1              have LLVM verify the IR of every module before compiling it (the tests do)
    \\  ZRUST_BACKEND=auto|llvm|zjit   the code generator: `auto`, the default, writes an unoptimized object file
    \\                                 with zjit and anything else with LLVM, and gives LLVM a module zjit refuses;
    \\                                 `zjit` makes that refusal an error
    \\  ZRUST_ZJIT_VERBOSE=1           print which modules zjit compiled and why it refused the others
    \\  ZRUST_ZJIT_VERBOSE=2           also list every refusal of a module zjit refused, with its place and ZRMIR
    \\  ZRUST_OBJECT_CACHE=<dir>       keep the object files LLVM writes in <dir>, keyed by the module's bytes, and copy
    \\                                 them from there instead of compiling a module again (off when unset)
    \\  ZRUST_OBJECT_CACHE_MAX_MB=<n>  trim the object cache to its most recently used entries past n MiB (10240)
    \\  ZRUST_CACHE_VERBOSE=1          print how many object files came from the object cache (any other value that
    \\                                 is not empty too: the shim decides where the line goes)
    \\
;

/// Turns LLVM's verifier on. Invalid IR is a bug in the lowering that LLVM's later stages would crash on or miscompile,
/// but every test program is compiled with the check, and in a build it costs a pass over every module for nothing.
const verify_env = "ZRUST_VERIFY_IR";

/// What `ZRUST_VERIFY_IR` says: unset or empty is off, `1` is on, anything else is a mistake worth stopping for, since
/// a misspelled value would otherwise silently leave the check off.
fn verifyRequested(value: ?[]const u8) error{InvalidValue}!bool {
    const set = value orelse return false;
    if (set.len == 0) return false;
    if (std.mem.eql(u8, set, "1")) return true;
    return error.InvalidValue;
}

/// Prints how the object cache did: what `scripts/bench_tokio_incremental.py` counts.
const cache_verbose_env = "ZRUST_CACHE_VERBOSE";

/// The object cache of this process (`ZRUST_OBJECT_CACHE`), shared by its threads.
var cache: ?object_cache.Cache = null;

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
    try std.testing.expect(!try verifyRequested(null));
    try std.testing.expect(!try verifyRequested(""));
    try std.testing.expect(try verifyRequested("1"));
    try std.testing.expectError(error.InvalidValue, verifyRequested("yes"));
    try std.testing.expectError(error.InvalidValue, verifyRequested("0"));
}

/// One module on its way through the code generator, and what came of it.
const Unit = struct {
    in: []const u8,
    /// Null when the module is only checked.
    out: ?[]const u8,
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
}

/// The module this thread is compiling, for a panic to name: a crash takes every module of the process with it, and
/// its stack trace does not say which one was at fault.
threadlocal var compiling: ?[]const u8 = null;

pub const panic = std.debug.FullPanic(panicNamingModule);

fn panicNamingModule(message: []const u8, first_trace_addr: ?usize) noreturn {
    if (compiling) |path| std.debug.print("zrust-codegen: {s}: the code generator crashed\n", .{path});
    std.debug.defaultPanic(message, first_trace_addr);
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;

    var check = false;
    var inputs: []const []const u8 = &.{};
    var outputs: []const []const u8 = &.{};
    var options: codegen.Options = .{};
    // Null leaves the pool of the process as it is: a thread per core.
    var threads: ?usize = null;
    var at: usize = 1;
    while (at < args.len) : (at += 1) {
        const arg = args[at];
        if (std.mem.eql(u8, arg, "--version")) {
            var major: c_uint = 0;
            var minor: c_uint = 0;
            var patch: c_uint = 0;
            // Asked of the loaded library, not of the headers: this is the LLVM that will actually generate code.
            llvm.LLVMGetVersion(&major, &minor, &patch);
            try out.print(
                "zrust-codegen {s} (LLVM {d}.{d}.{d})\n",
                .{ build_options.version, major, minor, patch },
            );
            try out.flush();
            return 0;
        } else if (std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            try out.flush();
            return 0;
        } else if (std.mem.eql(u8, arg, "--check")) {
            check = true;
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

    options.verify = verifyRequested(init.environ_map.get(verify_env)) catch {
        std.debug.print("zrust-codegen: {s} is `{s}`; set it to 1 or leave it empty\n", .{ verify_env, init.environ_map.get(verify_env).? });
        return 2;
    };

    const backend_name = init.environ_map.get("ZRUST_BACKEND") orelse "auto";
    options.backend = std.meta.stringToEnum(codegen.Backend, backend_name) orelse {
        std.debug.print("zrust-codegen: ZRUST_BACKEND is `{s}`, and is one of auto, llvm and zjit\n", .{backend_name});
        return 2;
    };
    const verbosity: Verbosity = .of(init.environ_map.get("ZRUST_ZJIT_VERBOSE"));
    const verbose = verbosity != .quiet;
    options.report = verbosity == .refusals;
    // `1` or a file the shim appends the line to: either way the shim reads it from stderr.
    const cache_verbose = if (init.environ_map.get(cache_verbose_env)) |value| value.len > 0 else false;
    if (!check) if (init.environ_map.get(object_cache.dir_env)) |cache_path| if (cache_path.len > 0) {
        const max_bytes = object_cache.maxBytes(init.environ_map.get(object_cache.max_env)) catch {
            std.debug.print("zrust-codegen: {s} is `{s}`; set it to a number of MiB of at least 1\n", .{ object_cache.max_env, init.environ_map.get(object_cache.max_env).? });
            return 2;
        };
        cache = object_cache.Cache.open(init.io, cache_path, try cacheSalt(init.arena.allocator(), init.io, options), max_bytes);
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
    for (units, inputs, 0..) |*unit, in, index| unit.* = .{ .in = in, .out = if (check) null else outputs[index] };

    codegen.registerBackends();
    // An LLVM built without threads leaves its shared state unguarded, so its modules are compiled one at a time.
    const parallel = llvm.LLVMIsMultithreaded() != 0;
    const wanted = threads orelse std.Thread.getCpuCount() catch 1;
    const workers = if (parallel) @min(wanted, units.len) else 1;
    // The pool of the standard library has a thread for each core but this one; `--threads` makes one of its size.
    var limited: ?std.Io.Threaded = if (threads) |count| .init(init.gpa, .{ .async_limit = .limited(count - 1) }) else null;
    defer if (limited) |*pool| pool.deinit();
    const io = if (limited) |*pool| pool.io() else init.io;
    var queue: Queue = .{ .units = units, .order = try largestFirst(results, io, units) };
    var group: std.Io.Group = .init;
    for (1..workers) |_| group.async(io, work, .{ init.gpa, results, io, &queue, options });
    work(init.gpa, results, io, &queue, options);
    try group.await(io);

    if (cache) |*open| {
        if (cache_verbose) std.debug.print("zrust-codegen: object cache: {d} hits, {d} misses\n", .{ open.hits.load(.monotonic), open.misses.load(.monotonic) });
        if (open.stored.load(.monotonic) > 0) try open.trim(init.io, init.gpa);
    }

    // In the order the modules were given, whichever finished first: the output of a build must not depend on timing.
    var failed = false;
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
    return @intFromBool(failed);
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
    compiling = unit.in;
    defer compiling = null;
    // A module and its source are dead weight once it is dealt with, and a crate has many of them.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const input = std.Io.Dir.cwd().readFileAlloc(io, unit.in, arena, .unlimited) catch |err| {
        return .{ .failed = try std.fmt.allocPrint(results, "cannot read {s}: {s}", .{ unit.in, @errorName(err) }) };
    };

    // The object of a module LLVM compiled before is copied from the cache, before the module is even decoded.
    const cache_key: ?object_cache.Key = lookup: {
        const out_path = unit.out orelse break :lookup null;
        const open = if (cache) |*open| open else break :lookup null;
        if (!goesToLlvm(options, input)) break :lookup null;
        const module_key = object_cache.key(&open.salt, input);
        if (open.fetch(io, &module_key, out_path)) return .compiled;
        break :lookup module_key;
    };

    var diagnostic: zrmir.Diagnostic = .{};
    // Only a check proves the file canonical; a build needs the module, not that proof.
    const read = if (unit.out == null) &zrmir.check else &zrmir.load;
    const module = read(arena, input, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return .{ .failed = try describe(results, unit, &diagnostic) },
    };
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
    const compiled = codegen.compile(arena, io, &module, out_path, options, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CodegenFailed => return .{ .failed = try describe(results, unit, &diagnostic) },
    };
    // Only what LLVM compiled on the way `goesToLlvm` foresaw: a module zjit compiled or refused is not cached.
    if (compiled == .llvm) if (cache_key) |*module_key| cache.?.store(io, module_key, out_path);
    return switch (compiled) {
        .llvm => .compiled,
        .zjit => .zjit,
        .fallback => |fallback| .{ .fallback = .{
            .reason = try results.dupe(u8, fallback.reason),
            .details = try zjit.describeRefusals(results, fallback.refusals),
        } },
    };
}

/// Whether `codegen.compile` gives the module straight to LLVM, as far as can be told without decoding it. The object
/// cache is used for those modules alone, so that what zjit compiles is decided exactly as without the cache. A module
/// whose optimization level cannot be read is not cached.
fn goesToLlvm(options: codegen.Options, input: []const u8) bool {
    return switch (options.backend) {
        .llvm => true,
        .zjit => false,
        .auto => options.output != .obj or
            !std.mem.eql(u8, object_cache.peekOptLevel(input) orelse return false, "none"),
    };
}

test goesToLlvm {
    const unoptimized = "{\"magic\":\"ZRMIR\",\"opt_level\":\"none\"}";
    const optimized = "{\"magic\":\"ZRMIR\",\"opt_level\":\"more\"}";
    try std.testing.expect(goesToLlvm(.{ .backend = .llvm }, unoptimized));
    try std.testing.expect(!goesToLlvm(.{ .backend = .zjit }, optimized));
    try std.testing.expect(!goesToLlvm(.{ .backend = .auto }, unoptimized));
    try std.testing.expect(goesToLlvm(.{ .backend = .auto }, optimized));
    try std.testing.expect(goesToLlvm(.{ .backend = .auto, .output = .@"llvm-ir" }, unoptimized));
    try std.testing.expect(!goesToLlvm(.{ .backend = .auto }, "{\"magic\":\"ZRMIR\"}"));
}

/// What every object of this process depends on besides its module: this very program, the LLVM it loaded, the code
/// generator asked for and the kind of output.
fn cacheSalt(arena: std.mem.Allocator, io: std.Io, options: codegen.Options) !object_cache.Digest {
    const path = try std.process.executablePathAlloc(io, arena);
    const program = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited);
    var major: c_uint = 0;
    var minor: c_uint = 0;
    var patch: c_uint = 0;
    llvm.LLVMGetVersion(&major, &minor, &patch);
    const llvm_version = try std.fmt.allocPrint(arena, "{d}.{d}.{d}", .{ major, minor, patch });
    return object_cache.salt(program, llvm_version, @tagName(options.backend), @tagName(options.output));
}

test {
    _ = object_cache;
}

/// The diagnostic of a unit, copied out of the arena that dies with it.
fn describe(results: std.mem.Allocator, unit: *const Unit, diagnostic: *const zrmir.Diagnostic) ![]const u8 {
    return std.fmt.allocPrint(results, "{s}: {s}", .{ unit.in, diagnostic.message });
}
