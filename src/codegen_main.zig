const std = @import("std");
const build_options = @import("build_options");
const llvm = @import("llvm_c");
const codegen = @import("codegen.zig");
const zrmir = @import("zrmir.zig");

const usage =
    \\usage: zrust-codegen --in <file.zrmir>... --out <file>... [--emit=obj|llvm-ir]
    \\       zrust-codegen --check --in <file.zrmir>...
    \\       zrust-codegen --version
    \\
    \\  --in       the ZRMIR modules to compile, one codegen unit each
    \\  --out      where to write the results: one file for each module, in the same order
    \\  --emit     what to write: object files (the default) or the LLVM IR as text
    \\  --check    decode and validate the modules, generate nothing
    \\
    \\The modules are dealt with in parallel. The target, the CPU and the optimization level are the ones each
    \\module names.
    \\
    \\ZRUST_BACKEND=auto|llvm|zjit picks the code generator. `auto`, the default, writes an unoptimized object file
    \\with zjit and anything else with LLVM, and gives a module zjit refuses to LLVM; `zjit` makes that refusal an
    \\error. ZRUST_ZJIT_VERBOSE=1 prints which modules zjit compiled and why it refused the others.
    \\
;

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
        /// Compiled by LLVM after zjit refused it, for this reason.
        fallback: []const u8,
        /// What `--check` says of a module that passed.
        checked: []const u8,
        /// Why the module was not compiled.
        failed: []const u8,
        out_of_memory,
    };
};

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
    var output: codegen.Output = .obj;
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
        } else if (std.mem.startsWith(u8, arg, "--emit=")) {
            const kind = arg["--emit=".len..];
            output = std.meta.stringToEnum(codegen.Output, kind) orelse {
                std.debug.print("zrust-codegen: unknown output kind `{s}`\n{s}", .{ kind, usage });
                return 2;
            };
        } else {
            std.debug.print("zrust-codegen: unknown argument `{s}`\n{s}", .{ arg, usage });
            return 2;
        }
    }

    const backend_name = init.environ_map.get("ZRUST_BACKEND") orelse "auto";
    const backend = std.meta.stringToEnum(codegen.Backend, backend_name) orelse {
        std.debug.print("zrust-codegen: ZRUST_BACKEND is `{s}`, and is one of auto, llvm and zjit\n", .{backend_name});
        return 2;
    };
    const verbose = if (init.environ_map.get("ZRUST_ZJIT_VERBOSE")) |value| std.mem.eql(u8, value, "1") else false;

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
    // The pool of the standard library: a thread for each core, this one included, which takes a unit itself
    // whenever the others are busy.
    var group: std.Io.Group = .init;
    for (units) |*unit| {
        if (parallel) {
            group.async(init.io, run, .{ init.gpa, results, init.io, unit, output, backend });
        } else {
            run(init.gpa, results, init.io, unit, output, backend);
        }
    }
    try group.await(init.io);

    // In the order the modules were given, whichever finished first: the output of a build must not depend on timing.
    var failed = false;
    for (units) |*unit| switch (unit.result) {
        .compiled => {},
        .zjit => if (verbose) std.debug.print("zrust-codegen: {s}: zjit\n", .{unit.in}),
        .fallback => |reason| if (verbose) std.debug.print("zrust-codegen: {s}: LLVM, zjit refused it: {s}\n", .{ unit.in, reason }),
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

fn run(
    gpa: std.mem.Allocator,
    results: std.mem.Allocator,
    io: std.Io,
    unit: *Unit,
    output: codegen.Output,
    backend: codegen.Backend,
) void {
    unit.result = process(gpa, results, io, unit, output, backend) catch .out_of_memory;
}

fn process(
    gpa: std.mem.Allocator,
    results: std.mem.Allocator,
    io: std.Io,
    unit: *const Unit,
    output: codegen.Output,
    backend: codegen.Backend,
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

    var diagnostic: zrmir.Diagnostic = .{};
    const module = zrmir.check(arena, input, &diagnostic) catch |err| switch (err) {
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
    const compiled = codegen.compile(arena, io, &module, out_path, output, backend, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CodegenFailed => return .{ .failed = try describe(results, unit, &diagnostic) },
    };
    return switch (compiled) {
        .llvm => .compiled,
        .zjit => .zjit,
        .fallback => |reason| .{ .fallback = try results.dupe(u8, reason) },
    };
}

/// The diagnostic of a unit, copied out of the arena that dies with it.
fn describe(results: std.mem.Allocator, unit: *const Unit, diagnostic: *const zrmir.Diagnostic) ![]const u8 {
    return std.fmt.allocPrint(results, "{s}: {s}", .{ unit.in, diagnostic.message });
}
