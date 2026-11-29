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
    \\Environment:
    \\  ZRUST_VERIFY_IR=1   have LLVM verify the IR of every module before compiling it (the tests do)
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
    var options: codegen.Options = .{};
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
            group.async(init.io, run, .{ init.gpa, results, init.io, unit, options });
        } else {
            run(init.gpa, results, init.io, unit, options);
        }
    }
    try group.await(init.io);

    // In the order the modules were given, whichever finished first: the output of a build must not depend on timing.
    var failed = false;
    for (units) |*unit| switch (unit.result) {
        .compiled => {},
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
    codegen.compile(arena, &module, out_path, options, &diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CodegenFailed => return .{ .failed = try describe(results, unit, &diagnostic) },
    };
    return .compiled;
}

/// The diagnostic of a unit, copied out of the arena that dies with it.
fn describe(results: std.mem.Allocator, unit: *const Unit, diagnostic: *const zrmir.Diagnostic) ![]const u8 {
    return std.fmt.allocPrint(results, "{s}: {s}", .{ unit.in, diagnostic.message });
}
