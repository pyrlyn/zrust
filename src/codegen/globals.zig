//! Global memory: the statics of a unit, and the memory without a name its constants point into.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const attributes = @import("attributes.zig");
const consts = @import("consts.zig");
const module = @import("module.zig");
const types = @import("types.zig");

const Lowering = module.Lowering;

/// Makes the global of a static the unit defines, without its contents: those may point at any other static, this
/// one included.
pub fn declare(l: *const Lowering, item: *const schema.Static) codegen.Error!llvm.LLVMValueRef {
    const name = try nameOf(l, item.symbol);
    if (llvm.LLVMGetNamedGlobal(l.module, name) != null) return l.malformed("the static `{s}` is defined twice", .{name});
    if (isEmulated(l, item.symbol)) return declareEmulated(l, item);

    const value = llvm.LLVMAddGlobal(l.module, try consts.shape(l, &item.init.memory), name);
    module.define(value, item.linkage, item.visibility);
    // The validator has bounded the alignment.
    llvm.LLVMSetAlignment(value, @intCast(item.init.@"align"));
    // A static that is written, through `static mut` or through a cell, must not land in read-only memory.
    llvm.LLVMSetGlobalConstant(value, @intFromBool(!item.init.mutable));
    try perThread(l, value, item.symbol);
    try attributes.ofDefinition(l, value, item.link_section);
    return value;
}

pub fn initialize(l: *const Lowering, item: *const schema.Static) codegen.Error!void {
    const global = if (isEmulated(l, item.symbol))
        llvm.LLVMGetNamedGlobal(l.module, try emulatedName(l, template_prefix, item.symbol)) orelse
            return l.malformed("the template of a thread-local static is missing", .{})
    else
        try staticOf(l, item.symbol);
    llvm.LLVMSetInitializer(global, try consts.initializer(l, &item.init.memory));
}

// ---- Emulated thread-local storage ----------------------------------------------------------------------------------
//
// With `-Z tls-model=emulated` (zrust's JIT mode, docs/ZJIT.md) a thread-local static is not a thread-local global,
// which a JIT without a platform runtime cannot place, but what LLVM's own emulation makes of one, so that objects of
// both agree: a control variable `__emutls_v.<name>` with the static's linkage, `{ size, align, index, template }`,
// and a read-only template `__emutls_t.<name>` with the initial bytes. A thread's copy is
// `__emutls_get_address(&control)`, which the runtime (`zrust-jit`) provides and allocates on first use.

/// The prefix of the control variable of an emulated thread-local static, as LLVM names it.
const control_prefix = "__emutls_v.";
/// The prefix of the template of an emulated thread-local static, as LLVM names it.
const template_prefix = "__emutls_t.";
/// The runtime function that finds the calling thread's copy of an emulated thread-local static.
const emutls_get_address = "__emutls_get_address";

fn isEmulated(l: *const Lowering, id: schema.SymbolId) bool {
    const symbol = &l.source.symbols[id.index()];
    return l.source.target.tls_model == .emulated and symbol.kind == .static and symbol.kind.static.thread_local;
}

fn emulatedName(l: *const Lowering, comptime prefix: []const u8, id: schema.SymbolId) codegen.Error![:0]const u8 {
    const symbol = &l.source.symbols[id.index()];
    return std.fmt.allocPrintSentinel(l.arena, prefix ++ "{s}", .{symbol.name}, 0) catch return error.OutOfMemory;
}

fn declareEmulated(l: *const Lowering, item: *const schema.Static) codegen.Error!llvm.LLVMValueRef {
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    const word = types.pointerSized(l);
    const template = llvm.LLVMAddGlobal(l.module, try consts.shape(l, &item.init.memory), try emulatedName(l, template_prefix, item.symbol));
    llvm.LLVMSetLinkage(template, llvm.LLVMPrivateLinkage);
    llvm.LLVMSetAlignment(template, @intCast(item.init.@"align"));
    llvm.LLVMSetGlobalConstant(template, 1);

    var fields = [_]llvm.LLVMTypeRef{ word, word, pointer, pointer };
    const control_type = llvm.LLVMStructTypeInContext(l.context, &fields, fields.len, 0);
    const control = llvm.LLVMAddGlobal(l.module, control_type, try emulatedName(l, control_prefix, item.symbol));
    module.define(control, item.linkage, item.visibility);
    llvm.LLVMSetAlignment(control, @intCast(l.source.target.pointer_width / 8));
    var values = [_]llvm.LLVMValueRef{
        // The bytes are written in hexadecimal, two digits for each.
        llvm.LLVMConstInt(word, item.init.memory.bytes.len / 2, 0),
        llvm.LLVMConstInt(word, item.init.@"align", 0),
        llvm.LLVMConstNull(pointer),
        template,
    };
    llvm.LLVMSetInitializer(control, llvm.LLVMConstStructInContext(l.context, &values, values.len, 0));
    try attributes.ofDefinition(l, control, item.link_section);
    return control;
}

/// The control variable of an emulated thread-local static, declared on first use when the unit does not define it.
fn controlOf(l: *const Lowering, id: schema.SymbolId) codegen.Error!llvm.LLVMValueRef {
    const name = try emulatedName(l, control_prefix, id);
    if (llvm.LLVMGetNamedGlobal(l.module, name)) |known| return known;
    const value = llvm.LLVMAddGlobal(l.module, types.bytes(l, 0), name);
    attributes.assumeLocal(l, value, .declaration);
    return value;
}

fn emulatedAddress(l: *const Lowering, id: schema.SymbolId) codegen.Error!llvm.LLVMValueRef {
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    var params = [_]llvm.LLVMTypeRef{pointer};
    const fn_type = llvm.LLVMFunctionType(pointer, &params, params.len, 0);
    const callee = llvm.LLVMGetNamedFunction(l.module, emutls_get_address) orelse
        llvm.LLVMAddFunction(l.module, emutls_get_address, fn_type);
    var args = [_]llvm.LLVMValueRef{try controlOf(l, id)};
    return llvm.LLVMBuildCall2(l.builder, fn_type, callee, &args, args.len, "");
}

/// The global of a static, declared on first use when the unit does not define it.
pub fn staticOf(l: *const Lowering, id: schema.SymbolId) codegen.Error!llvm.LLVMValueRef {
    const name = try nameOf(l, id);
    if (llvm.LLVMGetNamedGlobal(l.module, name)) |known| return known;
    // All that is known of a static defined elsewhere is its address, so nothing is promised about what is there:
    // no size and no alignment.
    const value = llvm.LLVMAddGlobal(l.module, types.bytes(l, 0), name);
    try perThread(l, value, id);
    attributes.assumeLocal(l, value, .declaration);
    return value;
}

/// The address of a thread-local static in the thread that asks. It is asked for where it is used: no constant is
/// the address in every thread.
pub fn threadLocal(l: *const Lowering, id: schema.SymbolId) codegen.Error!llvm.LLVMValueRef {
    const symbol = &l.source.symbols[id.index()];
    if (!symbol.kind.static.thread_local) return l.malformed("the static `{s}` is not thread-local", .{symbol.name});
    if (isEmulated(l, id)) return emulatedAddress(l, id);
    const global = try staticOf(l, id);
    return l.callIntrinsic("llvm.threadlocal.address", &.{llvm.LLVMTypeOf(global)}, &.{global});
}

/// Gives every thread its own copy of a global whose static is thread-local.
fn perThread(l: *const Lowering, value: llvm.LLVMValueRef, id: schema.SymbolId) codegen.Error!void {
    // `nameOf` has checked that the symbol is a static.
    if (!l.source.symbols[id.index()].kind.static.thread_local) return;
    llvm.LLVMSetThreadLocalMode(value, switch (l.source.target.tls_model) {
        .general_dynamic => llvm.LLVMGeneralDynamicTLSModel,
        .local_dynamic => llvm.LLVMLocalDynamicTLSModel,
        .initial_exec => llvm.LLVMInitialExecTLSModel,
        .local_exec => llvm.LLVMLocalExecTLSModel,
        // `declare` and `threadLocal` make no thread-local global for these.
        .emulated => return l.malformed("an emulated thread-local static has a thread-local global", .{}),
    });
}

fn nameOf(l: *const Lowering, id: schema.SymbolId) codegen.Error![:0]const u8 {
    const symbol = &l.source.symbols[id.index()];
    if (symbol.kind != .static) return l.malformed("the function `{s}` is used as a static", .{symbol.name});
    return l.arena.dupeSentinel(u8, symbol.name, 0);
}

/// The address a pointer in a constant stands for: `offset` bytes into what the allocation is.
pub fn address(l: *const Lowering, id: schema.AllocId, offset: u64) codegen.Error!llvm.LLVMValueRef {
    const word = types.pointerSized(l);
    const base = switch (l.source.allocs[id.index()]) {
        .memory => |*allocation| base: {
            // Memory of no bytes has no address of its own. A pointer into it only has to be aligned and not null,
            // and rustc makes it the alignment itself.
            if (allocation.memory.bytes.len == 0) {
                const dangling = llvm.LLVMConstInt(word, allocation.@"align" +% offset, 0);
                return llvm.LLVMConstIntToPtr(dangling, llvm.LLVMPointerTypeInContext(l.context, 0));
            }
            break :base try anonymous(l, id, allocation);
        },
        .function => |function| try l.functionOf(function.symbol),
        .static => |static| known: {
            const symbol = &l.source.symbols[static.symbol.index()];
            if (symbol.kind == .static and symbol.kind.static.thread_local) {
                return l.malformed("a constant points at the thread-local static `{s}`", .{symbol.name});
            }
            break :known try staticOf(l, static.symbol);
        },
        // The memory an unsizing cast points a new trait object at, so that both get the one global.
        .vtable => |vtable| return address(l, vtable.alloc, offset),
        // Nothing is addressed: the offset is a piece of the hash of the type, and the pointer is that number.
        .type_id => return llvm.LLVMConstIntToPtr(llvm.LLVMConstInt(word, offset, 0), llvm.LLVMPointerTypeInContext(l.context, 0)),
    };
    if (offset == 0) return base;
    var index = llvm.LLVMConstInt(word, offset, 0);
    // Not `inbounds`: a constant may hold a pointer that was moved out of its allocation and is never read through.
    return llvm.LLVMConstGEP2(llvm.LLVMInt8TypeInContext(l.context), base, &index, 1);
}

/// The global of memory without a name, made the first time something points at it.
fn anonymous(l: *const Lowering, id: schema.AllocId, allocation: *const schema.Allocation) codegen.Error!llvm.LLVMValueRef {
    const made = &l.allocs[id.index()];
    if (made.*) |value| return value;
    const value = private(l, try consts.shape(l, &allocation.memory), allocation.@"align", !allocation.mutable);
    // Known before its contents are: they may point back at it.
    made.* = value;
    llvm.LLVMSetInitializer(value, try consts.initializer(l, &allocation.memory));
    return value;
}

/// A global for the value of a constant that is used where it is written, to copy the value from.
pub fn constant(l: *const Lowering, memory: *const schema.Memory, alignment: u64) codegen.Error!llvm.LLVMValueRef {
    const value = private(l, try consts.shape(l, memory), alignment, true);
    llvm.LLVMSetInitializer(value, try consts.initializer(l, memory));
    return value;
}

fn private(l: *const Lowering, ty: llvm.LLVMTypeRef, alignment: u64, read_only: bool) llvm.LLVMValueRef {
    const value = llvm.LLVMAddGlobal(l.module, ty, "");
    llvm.LLVMSetLinkage(value, llvm.LLVMPrivateLinkage);
    // The validator has bounded the alignment.
    llvm.LLVMSetAlignment(value, @intCast(alignment));
    if (read_only) {
        llvm.LLVMSetGlobalConstant(value, 1);
        // Rust promises nothing about the address of a constant, so equal ones may share their bytes. Memory that is
        // written is another matter: two of those are two.
        llvm.LLVMSetUnnamedAddress(value, llvm.LLVMGlobalUnnamedAddr);
    }
    return value;
}
