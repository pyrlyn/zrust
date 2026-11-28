//! The functions of a program that nobody wrote. rustc asks a code generator to make them up, so they have no MIR:
//! what they do is said here.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const abi = @import("abi.zig");
const attributes = @import("attributes.zig");
const module = @import("module.zig");
const types = @import("types.zig");

const Lowering = module.Lowering;

/// Defines the function the system starts the program with: `int main(int argc, char **argv)`. It hands the Rust
/// `main` to the `start` lang item, which sets the runtime up around it, and returns what that returns.
pub fn entry(l: *const Lowering, item: *const schema.Entry) codegen.Error!void {
    const b = l.builder;
    const name = try l.arena.dupeSentinel(u8, item.name, 0);
    // A program may define the symbol itself, as `#[no_mangle] fn main`, and then it has two entry points.
    if (llvm.LLVMGetNamedFunction(l.module, name) != null or llvm.LLVMGetNamedGlobal(l.module, name) != null) {
        return codegen.fail(l.diagnostic, l.arena, "the program defines `{s}`, the name of its entry point, itself", .{item.name});
    }

    const int = llvm.LLVMIntTypeInContext(l.context, l.source.target.c_int_width);
    var params = [_]llvm.LLVMTypeRef{ int, llvm.LLVMPointerTypeInContext(l.context, 0) };
    const value = llvm.LLVMAddFunction(l.module, name, llvm.LLVMFunctionType(int, &params, params.len, 0));
    define(l, value);
    try attributes.ofEntry(l, value);
    llvm.LLVMPositionBuilderAtEnd(b, llvm.LLVMAppendBasicBlockInContext(l.context, value, "top"));

    // `start` takes the Rust `main`, the arguments of the process as the runtime keeps them, and what to do about
    // `SIGPIPE`; it returns the exit code.
    const start = try l.abiOf(item.start);
    const expected = [_]std.meta.Tag(schema.Primitive){ .pointer, .int, .pointer, .int };
    if (start.args.len != expected.len) return l.malformed("the `start` function takes {d} arguments", .{start.args.len});
    var kinds: [expected.len]schema.Scalar = undefined;
    for (start.args, expected, &kinds) |*arg, primitive, *kind| {
        kind.* = try direct(l, arg, primitive);
    }
    _ = try direct(l, &start.ret, .int);

    var args = [_]llvm.LLVMValueRef{
        try l.functionOf(item.main),
        llvm.LLVMBuildIntCast2(b, llvm.LLVMGetParam(value, 0), try types.scalar(l, kinds[1], .immediate), 1, ""),
        llvm.LLVMGetParam(value, 1),
        llvm.LLVMConstInt(try types.scalar(l, kinds[3], .immediate), item.sigpipe, 0),
    };
    const code = try abi.call(l, start, try l.functionOf(item.start), &args, null);
    _ = llvm.LLVMBuildRet(b, llvm.LLVMBuildIntCast2(b, code, int, 1, ""));
}

/// The scalar an argument or a result of `start` is passed as, which has to be of the kind its place asks for.
fn direct(l: *const Lowering, arg: *const schema.ArgAbi, primitive: std.meta.Tag(schema.Primitive)) codegen.Error!schema.Scalar {
    switch (try abi.classify(l, arg)) {
        .direct => |kind| if (kind.primitive == primitive) return kind,
        else => {},
    }
    return l.malformed("the `start` function passes `{s}` where a `{s}` belongs", .{ l.typeOf(arg.ty).name, @tagName(primitive) });
}

/// Defines one function the allocator is called through. It passes the call on to the allocator that is linked in,
/// or only returns where there is nothing to pass on: such a function exists to be found by the linker.
pub fn allocator(l: *const Lowering, item: *const schema.AllocatorShim) codegen.Error!void {
    const b = l.builder;
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    const params = try l.arena.alloc(llvm.LLVMTypeRef, item.params.len);
    for (params, item.params) |*param, kind| param.* = switch (kind) {
        .usize => types.pointerSized(l),
        .ptr => pointer,
    };
    const returned = if (item.ret == .ptr) pointer else llvm.LLVMVoidTypeInContext(l.context);
    const ty = llvm.LLVMFunctionType(returned, params.ptr, @intCast(params.len), 0);

    const name = try l.arena.dupeSentinel(u8, item.name, 0);
    if (llvm.LLVMGetNamedFunction(l.module, name) != null) return l.malformed("the allocator function `{s}` is there twice", .{item.name});
    const value = llvm.LLVMAddFunction(l.module, name, ty);
    define(l, value);
    // What an item of the source with nothing written on it would have, and the part the function plays for the
    // allocator, which LLVM is to know of the function it is reached through too.
    try attributes.ofItem(l, value, &.{
        .@"inline" = .none,
        .requires_inline = false,
        .optimize = .default,
        .flags = if (item.special) |*special| special[0..1] else &.{},
        .alloc_zeroed_variant = null,
        .target_features = &.{},
        .alignment = null,
        .link_section = null,
    });
    if (item.ret == .never) neverReturns(l, value);
    llvm.LLVMPositionBuilderAtEnd(b, llvm.LLVMAppendBasicBlockInContext(l.context, value, "entry"));

    const target_name = item.forwards_to orelse {
        if (item.ret != .unit or params.len != 0) return l.malformed("the allocator function `{s}` has nothing to call", .{item.name});
        _ = llvm.LLVMBuildRetVoid(b);
        return;
    };
    const target_z = try l.arena.dupeSentinel(u8, target_name, 0);
    const target = llvm.LLVMGetNamedFunction(l.module, target_z) orelse declared: {
        const callee = llvm.LLVMAddFunction(l.module, target_z, ty);
        // The allocator is a part of the program being linked, never of another library.
        llvm.LLVMSetVisibility(callee, llvm.LLVMHiddenVisibility);
        llvm.LLVMSetUnnamedAddress(callee, llvm.LLVMGlobalUnnamedAddr);
        if (item.ret == .never) neverReturns(l, callee);
        break :declared callee;
    };

    const args = try l.arena.alloc(llvm.LLVMValueRef, params.len);
    for (args, 0..) |*arg, index| arg.* = llvm.LLVMGetParam(value, @intCast(index));
    const result = llvm.LLVMBuildCall2(b, ty, target, args.ptr, @intCast(args.len), "");
    llvm.LLVMSetTailCall(result, 1);
    _ = if (item.ret == .ptr) llvm.LLVMBuildRet(b, result) else llvm.LLVMBuildRetVoid(b);
}

/// What a function made up by the compiler is to the linker: visible as the compilation says such symbols are, and
/// with an address nobody compares.
fn define(l: *const Lowering, value: llvm.LLVMValueRef) void {
    module.define(value, .external, l.source.default_visibility);
    llvm.LLVMSetUnnamedAddress(value, llvm.LLVMGlobalUnnamedAddr);
}

fn neverReturns(l: *const Lowering, value: llvm.LLVMValueRef) void {
    attributes.set(l, .{ .function = value }, attributes.function_index, "noreturn");
}
