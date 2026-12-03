//! The LLVM half of the atomic helpers (`atomics.zig`): writing the object that defines them, and reading which of
//! them an object names.

const std = @import("std");
const llvm = @import("llvm_c");

const atomics = @import("atomics.zig");
const attributes = @import("attributes.zig");
const codegen = @import("../codegen.zig");
const emit = @import("emit.zig");
const target = @import("target.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;

const Helper = atomics.Helper;

fn llvmOrdering(ordering: atomics.Ordering) llvm.LLVMAtomicOrdering {
    return switch (ordering) {
        .relaxed => llvm.LLVMAtomicOrderingMonotonic,
        .release => llvm.LLVMAtomicOrderingRelease,
        .acquire => llvm.LLVMAtomicOrderingAcquire,
        .acq_rel => llvm.LLVMAtomicOrderingAcquireRelease,
        .seq_cst => llvm.LLVMAtomicOrderingSequentiallyConsistent,
    };
}

/// Adds to `used` every helper the object file at `path` names, defines or calls, and tells how many it names.
pub fn helpersOf(arena: std.mem.Allocator, path: []const u8, used: *atomics.Used) error{ OutOfMemory, Unreadable }!usize {
    const path_z = try arena.dupeSentinel(u8, path, 0);
    var buffer: llvm.LLVMMemoryBufferRef = null;
    var message: [*c]u8 = null;
    if (llvm.LLVMCreateMemoryBufferWithContentsOfFile(path_z, &buffer, &message) != 0) {
        llvm.LLVMDisposeMessage(message);
        return error.Unreadable;
    }
    defer llvm.LLVMDisposeMemoryBuffer(buffer);
    const binary = llvm.LLVMCreateBinary(buffer, null, &message) orelse {
        llvm.LLVMDisposeMessage(message);
        return error.Unreadable;
    };
    defer llvm.LLVMDisposeBinary(binary);
    const symbols = llvm.LLVMObjectFileCopySymbolIterator(binary) orelse return error.Unreadable;
    defer llvm.LLVMDisposeSymbolIterator(symbols);
    var count: usize = 0;
    while (llvm.LLVMObjectFileIsSymbolIteratorAtEnd(binary, symbols) == 0) : (llvm.LLVMMoveToNextSymbol(symbols)) {
        const symbol = std.mem.span(llvm.LLVMGetSymbolName(symbols) orelse continue);
        const helper = atomics.parseName(symbol) orelse continue;
        atomics.mark(used, helper);
        count += 1;
    }
    return count;
}

/// Writes every helper of `used`, compiled for `for_target`, to an object file at `path`, in the order of their index
/// (so the same set always makes the same file).
pub fn write(
    arena: std.mem.Allocator,
    for_target: *const schema.Target,
    used: *const atomics.Used,
    path: []const u8,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!void {
    const machine = try target.createMachineFor(arena, for_target, .none, diagnostic);
    defer llvm.LLVMDisposeTargetMachine(machine);
    const context = llvm.LLVMContextCreate();
    defer llvm.LLVMContextDispose(context);
    const module = llvm.LLVMModuleCreateWithNameInContext("zrust_atomics", context);
    llvm.LLVMSetTarget(module, try arena.dupeSentinel(u8, for_target.llvm_target, 0));
    const layout = llvm.LLVMCreateTargetDataLayout(machine);
    defer llvm.LLVMDisposeTargetData(layout);
    llvm.LLVMSetModuleDataLayout(module, layout);
    const builder = llvm.LLVMCreateBuilderInContext(context);
    defer llvm.LLVMDisposeBuilder(builder);

    for (used, 0..) |word, w| {
        var bits = word;
        while (bits != 0) : (bits &= bits - 1) {
            const helper = Helper.fromIndex(w * atomics.word_bits + @ctz(bits));
            try define(arena, context, module, builder, helper);
        }
    }
    try emit.verify(arena, module, diagnostic);
    try emit.write(arena, module, machine, path, .obj, diagnostic);
}

fn define(
    arena: std.mem.Allocator,
    context: llvm.LLVMContextRef,
    module: llvm.LLVMModuleRef,
    b: llvm.LLVMBuilderRef,
    h: Helper,
) error{OutOfMemory}!void {
    const i64_ty = llvm.LLVMInt64TypeInContext(context);
    const ptr_ty = llvm.LLVMPointerTypeInContext(context, 0);
    const void_ty = llvm.LLVMVoidTypeInContext(context);
    var params_buffer: [3]llvm.LLVMTypeRef = .{ ptr_ty, i64_ty, i64_ty };
    const param_count: c_uint = @intCast(h.op.operands());
    const ret_ty = switch (h.op) {
        .store, .fence, .singlethreadfence => void_ty,
        else => i64_ty,
    };
    const fn_ty = llvm.LLVMFunctionType(ret_ty, &params_buffer, param_count, 0);
    var name_buffer: [atomics.name_max]u8 = undefined;
    const name = try arena.dupeSentinel(u8, h.name(&name_buffer), 0);
    const f = llvm.LLVMAddFunction(module, name, fn_ty);
    llvm.LLVMSetLinkage(f, llvm.LLVMLinkOnceODRLinkage);
    llvm.LLVMSetVisibility(f, llvm.LLVMHiddenVisibility);
    llvm.LLVMSetUnnamedAddress(f, llvm.LLVMGlobalUnnamedAddr);
    const nounwind = llvm.LLVMCreateEnumAttribute(context, llvm.LLVMGetEnumAttributeKindForName("nounwind", "nounwind".len), 0);
    attributes.add(.{ .function = f }, attributes.function_index, nounwind);
    llvm.LLVMPositionBuilderAtEnd(b, llvm.LLVMAppendBasicBlockInContext(context, f, "entry"));

    const ordering = llvmOrdering(h.ordering);
    switch (h.op) {
        .fence, .singlethreadfence => {
            _ = llvm.LLVMBuildFence(b, ordering, @intFromBool(h.op == .singlethreadfence), "");
            _ = llvm.LLVMBuildRetVoid(b);
            return;
        },
        else => {},
    }
    const int_ty = llvm.LLVMIntTypeInContext(context, h.bits);
    const bytes: c_uint = h.bits / 8;
    const at = llvm.LLVMGetParam(f, 0);
    const result = switch (h.op) {
        .load => loaded: {
            const value = llvm.LLVMBuildLoad2(b, int_ty, at, "");
            llvm.LLVMSetOrdering(value, ordering);
            llvm.LLVMSetVolatile(value, @intFromBool(h.@"volatile"));
            llvm.LLVMSetAlignment(value, bytes);
            break :loaded value;
        },
        .store => {
            const value = llvm.LLVMBuildTrunc(b, llvm.LLVMGetParam(f, 1), int_ty, "");
            const store = llvm.LLVMBuildStore(b, value, at);
            llvm.LLVMSetOrdering(store, ordering);
            llvm.LLVMSetVolatile(store, @intFromBool(h.@"volatile"));
            llvm.LLVMSetAlignment(store, bytes);
            _ = llvm.LLVMBuildRetVoid(b);
            return;
        },
        .cxchg, .cxchgweak => exchanged: {
            const expected = llvm.LLVMBuildTrunc(b, llvm.LLVMGetParam(f, 1), int_ty, "");
            const new = llvm.LLVMBuildTrunc(b, llvm.LLVMGetParam(f, 2), int_ty, "");
            const both = llvm.LLVMBuildAtomicCmpXchg(b, at, expected, new, ordering, llvmOrdering(h.failure), 0);
            break :exchanged llvm.LLVMBuildExtractValue(b, both, 0, "");
        },
        else => updated: {
            const op: llvm.LLVMAtomicRMWBinOp = switch (h.op) {
                .xchg => llvm.LLVMAtomicRMWBinOpXchg,
                .xadd => llvm.LLVMAtomicRMWBinOpAdd,
                .xsub => llvm.LLVMAtomicRMWBinOpSub,
                .@"and" => llvm.LLVMAtomicRMWBinOpAnd,
                .nand => llvm.LLVMAtomicRMWBinOpNand,
                .@"or" => llvm.LLVMAtomicRMWBinOpOr,
                .xor => llvm.LLVMAtomicRMWBinOpXor,
                .max => llvm.LLVMAtomicRMWBinOpMax,
                .min => llvm.LLVMAtomicRMWBinOpMin,
                .umax => llvm.LLVMAtomicRMWBinOpUMax,
                .umin => llvm.LLVMAtomicRMWBinOpUMin,
                else => unreachable,
            };
            const operand = llvm.LLVMBuildTrunc(b, llvm.LLVMGetParam(f, 1), int_ty, "");
            break :updated llvm.LLVMBuildAtomicRMW(b, op, at, operand, ordering, 0);
        },
    };
    // A 64-bit access needs no extension; LLVM folds the `zext` of an `i64` to itself away.
    const extended = if (h.bits == 64) result else llvm.LLVMBuildZExt(b, result, i64_ty, "");
    _ = llvm.LLVMBuildRet(b, extended);
}
