//! Lowers a ZRMIR module to an LLVM module.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;
const abi = @import("abi.zig");
const attributes = @import("attributes.zig");
const debuginfo = @import("debuginfo.zig");
const function = @import("function.zig");
const globals = @import("globals.zig");
const shims = @import("shims.zig");

/// What every part of the lowering needs: the module being read and the one being built.
pub const Lowering = struct {
    arena: std.mem.Allocator,
    source: *const schema.Module,
    context: llvm.LLVMContextRef,
    module: llvm.LLVMModuleRef,
    builder: llvm.LLVMBuilderRef,
    diagnostic: *zrmir.Diagnostic,
    /// By allocation: the global of memory without a name, once something has pointed at it.
    allocs: []llvm.LLVMValueRef,
    /// The debug info, in a module that has it.
    debug: ?*debuginfo.Unit = null,

    /// Refuses what the code generator cannot compile yet. That is the only alternative to compiling it correctly:
    /// nothing is skipped or approximated.
    pub fn unsupported(l: *const Lowering, comptime what: []const u8, args: anytype) codegen.Error {
        return codegen.fail(l.diagnostic, l.arena, what ++ " is not supported yet", args);
    }

    /// For input that passed the validator and still contradicts itself.
    pub fn malformed(l: *const Lowering, comptime what: []const u8, args: anytype) codegen.Error {
        return codegen.fail(l.diagnostic, l.arena, "the ZRMIR is inconsistent: " ++ what, args);
    }

    pub fn typeOf(l: *const Lowering, id: schema.TypeId) *const schema.Type {
        return &l.source.types[id.index()];
    }

    /// The type as a message names it, for `{f}`.
    pub fn typeLabel(l: *const Lowering, id: schema.TypeId) zrmir.TypeLabel {
        return .of(l.source, id);
    }

    pub fn layoutOf(l: *const Lowering, id: schema.LayoutId) *const schema.Layout {
        return &l.source.layouts[id.index()];
    }

    /// The LLVM function of a symbol, declared on first use: a module calls more functions than it defines.
    pub fn functionOf(l: *const Lowering, id: schema.SymbolId) codegen.Error!llvm.LLVMValueRef {
        const symbol = &l.source.symbols[id.index()];
        return switch (symbol.kind) {
            .@"fn" => |kind| abi.declare(l, symbol.name, &l.source.fn_abis[kind.abi.index()], &l.source.fn_attrs[kind.attrs.index()]),
            .static => l.malformed("the static `{s}` is used as a function", .{symbol.name}),
        };
    }

    /// How the function of a symbol is called.
    pub fn abiOf(l: *const Lowering, id: schema.SymbolId) codegen.Error!*const schema.FnAbi {
        const symbol = &l.source.symbols[id.index()];
        return switch (symbol.kind) {
            .@"fn" => |kind| &l.source.fn_abis[kind.abi.index()],
            .static => l.malformed("the static `{s}` is used as a function", .{symbol.name}),
        };
    }

    /// The function that tells the unwinder what the landing pads of a function do with what is thrown through it.
    pub fn personality(l: *const Lowering) codegen.Error!llvm.LLVMValueRef {
        const name = l.source.eh_personality orelse return l.unsupported("unwinding on a target without landing pads", .{});
        const name_z = try l.arena.dupeSentinel(u8, name, 0);
        if (llvm.LLVMGetNamedFunction(l.module, name_z)) |declared| return declared;
        // Nothing here calls it, so how it is called does not matter: rustc declares it like this where it has no
        // more to go by.
        const ty = llvm.LLVMFunctionType(llvm.LLVMInt32TypeInContext(l.context), null, 0, 1);
        return llvm.LLVMAddFunction(l.module, name_z, ty);
    }

    /// What a landing pad gives: the exception, and a number that says which of the pad's clauses took it.
    pub fn caughtType(l: *const Lowering) llvm.LLVMTypeRef {
        var fields = [_]llvm.LLVMTypeRef{ llvm.LLVMPointerTypeInContext(l.context, 0), llvm.LLVMInt32TypeInContext(l.context) };
        return llvm.LLVMStructTypeInContext(l.context, &fields, fields.len, 0);
    }

    /// Starts a landing pad of `clauses` clauses in the block being built, a block of `catching` with nothing in it yet.
    pub fn landingPad(l: *const Lowering, catching: llvm.LLVMValueRef, clauses: c_uint) codegen.Error!llvm.LLVMValueRef {
        llvm.LLVMSetPersonalityFn(catching, try l.personality());
        return llvm.LLVMBuildLandingPad(l.builder, l.caughtType(), null, clauses, "");
    }

    /// Calls an LLVM intrinsic. `overloads` are the types that pick one of its versions, in the order LLVM documents
    /// for the intrinsic; the name is without them.
    pub fn callIntrinsic(
        l: *const Lowering,
        name: []const u8,
        overloads: []const llvm.LLVMTypeRef,
        args: []const llvm.LLVMValueRef,
    ) llvm.LLVMValueRef {
        const id = llvm.LLVMLookupIntrinsicID(name.ptr, name.len);
        // Only names written in this program get here, so an unknown one is a typo in it.
        std.debug.assert(id != 0);
        // The C API takes mutable pointers and changes nothing.
        const overload_types: [*c]llvm.LLVMTypeRef = @constCast(overloads.ptr);
        return llvm.LLVMBuildCall2(
            l.builder,
            llvm.LLVMIntrinsicGetType(l.context, id, overload_types, overloads.len),
            llvm.LLVMGetIntrinsicDeclaration(l.module, id, overload_types, overloads.len),
            @constCast(args.ptr),
            @intCast(args.len),
            "",
        );
    }
};

pub fn lowerModule(
    arena: std.mem.Allocator,
    source: *const schema.Module,
    context: llvm.LLVMContextRef,
    machine: llvm.LLVMTargetMachineRef,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!llvm.LLVMModuleRef {
    const module = llvm.LLVMModuleCreateWithNameInContext(try arena.dupeSentinel(u8, source.cgu_name, 0), context);
    llvm.LLVMSetTarget(module, try arena.dupeSentinel(u8, source.target.llvm_target, 0));
    // LLVM's own data layout for the target, not the string in the ZRMIR: that one is written by rustc for the LLVM
    // rustc ships, a later version than ours. Nothing depends on the difference, because no type is laid out by LLVM.
    const data_layout = llvm.LLVMCreateTargetDataLayout(machine);
    defer llvm.LLVMDisposeTargetData(data_layout);
    llvm.LLVMSetModuleDataLayout(module, data_layout);

    const builder = llvm.LLVMCreateBuilderInContext(context);
    defer llvm.LLVMDisposeBuilder(builder);
    const allocs = try arena.alloc(llvm.LLVMValueRef, source.allocs.len);
    @memset(allocs, null);
    var lowering: Lowering = .{
        .arena = arena,
        .source = source,
        .context = context,
        .module = module,
        .builder = builder,
        .diagnostic = diagnostic,
        .allocs = allocs,
    };
    var debug: debuginfo.Unit = undefined;
    if (source.debug) |*described| {
        debug = try .init(&lowering, described);
        lowering.debug = &debug;
    }
    defer if (lowering.debug) |unit| unit.deinit();

    // Declared before anything mentions them, so that a call or a pointer finds its target with the linkage of the
    // definition whichever of the two comes first in the module.
    var kept: std.ArrayList(llvm.LLVMValueRef) = .empty;
    var kept_by_linker: std.ArrayList(llvm.LLVMValueRef) = .empty;
    for (source.statics) |*item| {
        const value = try globals.declare(&lowering, item);
        switch (item.used) {
            .none => {},
            .compiler => try kept.append(arena, value),
            .linker => try kept_by_linker.append(arena, value),
        }
    }
    for (source.functions) |*item| {
        const value = try lowering.functionOf(item.symbol);
        define(value, item.linkage, item.visibility);
        // `functionOf` has checked that the symbol is a function.
        const attrs = &source.fn_attrs[source.symbols[item.symbol.index()].kind.@"fn".attrs.index()];
        try attributes.ofDefinition(&lowering, value, attrs.link_section);
    }
    for (source.statics) |*item| try globals.initialize(&lowering, item);
    for (source.functions) |*item| {
        const symbol = &source.symbols[item.symbol.index()];
        // The validator has checked that the symbol of a function is one.
        const fn_abi = &source.fn_abis[symbol.kind.@"fn".abi.index()];
        try function.lower(&lowering, item, symbol.name, fn_abi, try lowering.functionOf(item.symbol));
    }
    if (source.entry) |*item| try shims.entry(&lowering, item);
    for (source.allocator_shim) |*item| try shims.allocator(&lowering, item);
    attributes.keep(&lowering, "llvm.compiler.used", kept.items);
    attributes.keep(&lowering, "llvm.used", kept_by_linker.items);
    attributes.ofModule(&lowering);
    return module;
}

/// Gives a declared function or static what only its definition knows.
pub fn define(value: llvm.LLVMValueRef, linkage: schema.Linkage, visibility: schema.Visibility) void {
    llvm.LLVMSetLinkage(value, switch (linkage) {
        .external => llvm.LLVMExternalLinkage,
        .available_externally => llvm.LLVMAvailableExternallyLinkage,
        .link_once_any => llvm.LLVMLinkOnceAnyLinkage,
        .link_once_odr => llvm.LLVMLinkOnceODRLinkage,
        .weak_any => llvm.LLVMWeakAnyLinkage,
        .weak_odr => llvm.LLVMWeakODRLinkage,
        .internal => llvm.LLVMInternalLinkage,
        .external_weak => llvm.LLVMExternalWeakLinkage,
    });
    llvm.LLVMSetVisibility(value, switch (visibility) {
        .default => llvm.LLVMDefaultVisibility,
        .hidden => llvm.LLVMHiddenVisibility,
        .protected => llvm.LLVMProtectedVisibility,
    });
}
