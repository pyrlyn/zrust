//! The LLVM half of `zrust-codegen`, as a library of its own: everything that needs libLLVM, which the program loads
//! the first time a build needs it (`codegen/llvm_library.zig`) and most launches of a build never do.
//! `codegen/llvm_abi.zig` is all the two know of each other.

const std = @import("std");
const llvm = @import("llvm_c");

const abi = @import("codegen/llvm_abi.zig");
const atomics = @import("codegen/atomics.zig");
const atomics_llvm = @import("codegen/atomics_llvm.zig");
const codegen = @import("codegen.zig");
const emit = @import("codegen/emit.zig");
const lowerModule = @import("codegen/module.zig").lowerModule;
const target = @import("codegen/target.zig");
const zrmir = @import("zrmir.zig");

pub const panic = std.debug.FullPanic(codegen.panicNamingModule);

/// What a call works in and what a message is made of. The program's allocator stays on its side: the two share no
/// state, and a message is given back through `release`.
const gpa = std.heap.smp_allocator;

const exported: abi.Api = .{
    .identity = &identity,
    .start = &start,
    .llvm_version = &llvmVersion,
    .compile = &compile,
    .write_helpers = &writeHelpers,
    .object_helpers = &objectHelpers,
    .release = &release,
};

comptime {
    for (@typeInfo(abi.Api).@"struct".field_names) |name| {
        @export(@field(exported, name), .{ .name = abi.Api.symbol_prefix ++ name });
    }
}

fn identity() callconv(.c) abi.Bytes {
    return .of(abi.identity);
}

fn start() callconv(.c) bool {
    target.registerBackends();
    return llvm.LLVMIsMultithreaded() != 0;
}

fn llvmVersion(version: *abi.LlvmVersion) callconv(.c) void {
    llvm.LLVMGetVersion(&version.major, &version.minor, &version.patch);
}

fn compile(request: *const abi.Compile, message: *abi.Message) callconv(.c) abi.Status {
    codegen.compiling = request.name.slice();
    defer codegen.compiling = null;
    // A module and everything built from it are dead weight once its object is written.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var diagnostic: zrmir.Diagnostic = .{};
    compileUnit(arena_state.allocator(), request, &diagnostic) catch |err| return failed(err, &diagnostic, message);
    return .ok;
}

fn compileUnit(arena: std.mem.Allocator, request: *const abi.Compile, diagnostic: *zrmir.Diagnostic) codegen.Error!void {
    const output = std.enums.fromInt(codegen.Output, request.output) orelse {
        return codegen.fail(diagnostic, arena, "the LLVM half of zrust-codegen was asked for an output it does not know ({d})", .{request.output});
    };
    const source = zrmir.load(arena, request.unit.slice(), diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return error.CodegenFailed,
    };
    const machine = try target.createMachine(arena, &source, diagnostic);
    defer llvm.LLVMDisposeTargetMachine(machine);
    // Owns the module: disposing of the context disposes of everything built in it.
    const context = llvm.LLVMContextCreate();
    defer llvm.LLVMContextDispose(context);

    const module = try lowerModule(arena, &source, context, machine, diagnostic);
    if (request.verify) try emit.verify(arena, module, diagnostic);
    try emit.optimize(arena, module, machine, source.opt_level, request.verify_each, diagnostic);
    try emit.write(arena, module, machine, request.out_path.slice(), output, diagnostic);
}

fn writeHelpers(request: *const abi.Helpers, message: *abi.Message) callconv(.c) abi.Status {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostic: zrmir.Diagnostic = .{};
    const for_target = request.target.decoded() orelse {
        diagnostic.message = "the LLVM half of zrust-codegen was given a target it cannot read";
        return failed(error.CodegenFailed, &diagnostic, message);
    };
    atomics_llvm.write(arena, &for_target, request.used, request.out_path.slice(), &diagnostic) catch |err| {
        return failed(err, &diagnostic, message);
    };
    return .ok;
}

fn objectHelpers(path: abi.Bytes, used: *atomics.Used, count: *usize) callconv(.c) abi.Status {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    count.* = atomics_llvm.helpersOf(arena_state.allocator(), path.slice(), used) catch |err| return switch (err) {
        error.OutOfMemory => .out_of_memory,
        error.Unreadable => .failed,
    };
    return .ok;
}

fn release(message: *abi.Message) callconv(.c) void {
    if (message.ptr) |ptr| gpa.free(ptr[0..message.len]);
    message.* = .{};
}

/// Hands the diagnostic of a failure over, outside the arena that dies with the call.
fn failed(err: codegen.Error, diagnostic: *const zrmir.Diagnostic, message: *abi.Message) abi.Status {
    switch (err) {
        error.OutOfMemory => return .out_of_memory,
        error.CodegenFailed => {
            const text = gpa.dupe(u8, diagnostic.message) catch return .out_of_memory;
            message.* = .{ .ptr = text.ptr, .len = text.len };
            return .failed;
        },
    }
}

test "a module that cannot be read fails with a message, and the message is given back" {
    var message: abi.Message = .{};
    const status = exported.compile(&.{
        .name = .of("unit.zrmir"),
        .unit = .of("{\"magic\":\"not ZRMIR\"}"),
        .out_path = .of("unit.o"),
        .output = @intFromEnum(codegen.Output.obj),
        .verify = false,
    }, &message);
    try std.testing.expectEqual(abi.Status.failed, status);
    try std.testing.expect(message.slice().len != 0);
    exported.release(&message);
    try std.testing.expectEqual(null, message.ptr);
    try std.testing.expectEqualStrings("", message.slice());
}

test "an output nobody knows is refused" {
    var message: abi.Message = .{};
    defer exported.release(&message);
    const unknown_output = @typeInfo(codegen.Output).@"enum".field_names.len;
    const status = exported.compile(&.{
        .name = .of("unit.zrmir"),
        .unit = .of(""),
        .out_path = .of("unit.o"),
        .output = unknown_output,
        .verify = false,
    }, &message);
    try std.testing.expectEqual(abi.Status.failed, status);
    try std.testing.expect(std.mem.find(u8, message.slice(), "an output it does not know") != null);
}

test "the library says it is the one the program was built with" {
    try std.testing.expectEqualStrings(abi.identity, exported.identity().slice());
}
