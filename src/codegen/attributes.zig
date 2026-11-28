//! What LLVM is told about a function, a static and the module besides their types.
//!
//! rustc says what the source and the command line ask for; which LLVM attribute follows from that is decided here,
//! the way rustc's own LLVM backend decides it, so that both compile a function under the same assumptions.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const Lowering = @import("module.zig").Lowering;
const target = @import("target.zig");

/// A function and a call of it have to agree on how values are passed, and a call through a pointer has only
/// itself to say so: the attributes go on both.
pub const Attributed = union(enum) {
    function: llvm.LLVMValueRef,
    call: llvm.LLVMValueRef,
};

/// Where the attributes of the function itself go. LLVM counts its parameters from one and keeps zero for the
/// result; its C header spells this index as -1.
pub const function_index: c_uint = std.math.maxInt(c_uint);

pub fn add(on: Attributed, index: c_uint, value: llvm.LLVMAttributeRef) void {
    switch (on) {
        .function => |function| llvm.LLVMAddAttributeAtIndex(function, index, value),
        .call => |site| llvm.LLVMAddCallSiteAttribute(site, index, value),
    }
}

/// An attribute LLVM knows by name. `value` is zero for one that is there or not, and the number of one that
/// carries a number.
pub fn enumAttribute(l: *const Lowering, name: []const u8, value: u64) llvm.LLVMAttributeRef {
    const kind = llvm.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
    // Only names written in this program get here, so an unknown one is a typo in it.
    std.debug.assert(kind != 0);
    return llvm.LLVMCreateEnumAttribute(l.context, kind, value);
}

/// An attribute that is a pair of strings: LLVM passes those on to whatever part of it reads them.
pub fn stringAttribute(l: *const Lowering, key: []const u8, value: []const u8) llvm.LLVMAttributeRef {
    return llvm.LLVMCreateStringAttribute(l.context, key.ptr, @intCast(key.len), value.ptr, @intCast(value.len));
}

pub fn set(l: *const Lowering, on: Attributed, index: c_uint, name: []const u8) void {
    add(on, index, enumAttribute(l, name, 0));
}

/// The LLVM this program runs with. What an attribute means has changed between versions, and rustc's backend
/// goes by the version in the same places.
pub fn llvmVersion() schema.LlvmVersion {
    var major: c_uint = 0;
    var minor: c_uint = 0;
    var patch: c_uint = 0;
    llvm.LLVMGetVersion(&major, &minor, &patch);
    return .{ .major = major, .minor = minor, .patch = patch };
}

fn llvmOlderThan(version: schema.LlvmVersion) bool {
    const ours = llvmVersion();
    if (ours.major != version.major) return ours.major < version.major;
    if (ours.minor != version.minor) return ours.minor < version.minor;
    return ours.patch < version.patch;
}

// Functions

/// What every function of the program has, whoever wrote it.
pub fn ofDeclaration(l: *const Lowering, value: llvm.LLVMValueRef) void {
    const on: Attributed = .{ .function = value };
    // Rust promises nothing about the address of a function, so equal ones may be merged.
    llvm.LLVMSetUnnamedAddress(value, llvm.LLVMGlobalUnnamedAddr);
    if (l.source.no_redzone) set(l, on, function_index, "noredzone");
    if (!l.source.needs_plt) set(l, on, function_index, "nonlazybind");
}

/// What a function has that was made from an item of the source: `attrs` is what the item's attributes say, the
/// rest is what the compilation asks of every function.
pub fn ofItem(l: *const Lowering, value: llvm.LLVMValueRef, attrs: *const schema.FnAttrs) codegen.Error!void {
    const on: Attributed = .{ .function = value };
    switch (attrs.optimize) {
        .default => sizeOptimized(l, value),
        .none => set(l, on, function_index, "optnone"),
        .size => {
            set(l, on, function_index, "minsize");
            set(l, on, function_index, "optsize");
        },
        .speed => {},
    }
    if (inlining(attrs)) |name| set(l, on, function_index, name);
    switch (l.source.unwind_tables) {
        .none => {},
        // LLVM's numbers for the two kinds of tables.
        .sync => add(on, function_index, enumAttribute(l, "uwtable", 1)),
        .async => add(on, function_index, enumAttribute(l, "uwtable", 2)),
    }
    framePointer(l, value);
    const probe: ?[]const u8 = switch (l.source.stack_probes) {
        .none => null,
        .@"inline" => "inline-asm",
        .call => |call| call.symbol,
        .inline_or_call => |either| if (llvmOlderThan(either.min_llvm_version)) either.symbol else "inline-asm",
    };
    if (probe) |how| add(on, function_index, stringAttribute(l, "probe-stack", how));

    if (has(attrs, .no_builtins)) add(on, function_index, stringAttribute(l, "no-builtins", ""));
    if (has(attrs, .cold)) set(l, on, function_index, "cold");
    if (has(attrs, .ffi_pure)) add(on, function_index, enumAttribute(l, "memory", memory_read));
    if (has(attrs, .ffi_const)) add(on, function_index, enumAttribute(l, "memory", memory_none));
    try allocating(l, value, attrs);
    // The validator has bounded the alignment.
    if (attrs.alignment) |alignment| llvm.LLVMSetAlignment(value, @intCast(alignment));

    targetCpu(l, value);
    if (try targetFeatures(l, attrs.target_features)) |features| {
        add(on, function_index, stringAttribute(l, "target-features", features));
    }
}

/// What a function has that the compiler makes up and that is not the work of an item: it is compiled for the same
/// machine as the rest.
pub fn ofGenerated(l: *const Lowering, value: llvm.LLVMValueRef) void {
    ofDeclaration(l, value);
    framePointer(l, value);
    targetCpu(l, value);
}

/// What the function the system starts the program with has, which rustc gives it one by one.
pub fn ofEntry(l: *const Lowering, value: llvm.LLVMValueRef) codegen.Error!void {
    ofGenerated(l, value);
    sizeOptimized(l, value);
    if (try targetFeatures(l, &.{})) |features| {
        add(.{ .function = value }, function_index, stringAttribute(l, "target-features", features));
    }
}

/// What a definition adds to a declaration: the section the source asks for, and that nothing outside what is
/// being linked can take its place.
pub fn ofDefinition(l: *const Lowering, value: llvm.LLVMValueRef, link_section: ?[]const u8) codegen.Error!void {
    if (link_section) |section| llvm.LLVMSetSection(value, try l.arena.dupeSentinel(u8, section, 0));
    assumeLocal(l, value, .definition);
}

fn has(attrs: *const schema.FnAttrs, flag: schema.FnFlag) bool {
    return std.mem.findScalarPos(schema.FnFlag, attrs.flags, 0, flag) != null;
}

/// What the command line says about size when the function says nothing about how it is to be optimized. Either
/// attribute tells LLVM to prefer small code, but one of its passes reads `optsize` alone, so the smallest asks for
/// both.
fn sizeOptimized(l: *const Lowering, value: llvm.LLVMValueRef) void {
    const on: Attributed = .{ .function = value };
    switch (l.source.opt_level) {
        .size => set(l, on, function_index, "optsize"),
        .size_min => {
            set(l, on, function_index, "minsize");
            set(l, on, function_index, "optsize");
        },
        else => {},
    }
}

fn inlining(attrs: *const schema.FnAttrs) ?[]const u8 {
    const wanted: schema.InlineAttr = if (attrs.optimize == .none)
        // LLVM does not take `optnone` without `noinline`.
        .never
    else if (attrs.@"inline" == .none and attrs.requires_inline)
        .hint
    else
        attrs.@"inline";
    return switch (wanted) {
        .none => null,
        .hint => "inlinehint",
        // LLVM before 23 inlines a function that must be inlined into a caller compiled without its target
        // features, where its instructions may not exist. Such a function stays one that may be inlined.
        .always => if (attrs.target_features.len != 0 and llvmVersion().major < 23) "inlinehint" else "alwaysinline",
        .force => "alwaysinline",
        .never => "noinline",
    };
}

fn framePointer(l: *const Lowering, value: llvm.LLVMValueRef) void {
    const kept: []const u8 = switch (l.source.frame_pointer) {
        .may_omit => return,
        .non_leaf => "non-leaf",
        .always => "all",
    };
    add(.{ .function = value }, function_index, stringAttribute(l, "frame-pointer", kept));
}

/// Functions are told the CPU they are compiled for one by one: with link-time optimization LLVM only inlines a
/// function into one that names the same.
fn targetCpu(l: *const Lowering, value: llvm.LLVMValueRef) void {
    add(.{ .function = value }, function_index, stringAttribute(l, "target-cpu", l.source.target.cpu));
}

// `memory` carries two bits for each kind of memory LLVM tells apart, six kinds in LLVM 22: the first bit says the
// function may read it, the second that it may write it.
const memory_none: u64 = 0;
const memory_read: u64 = 0b01_01_01_01_01_01;

// The bits of `allockind`.
const alloc_new: u64 = 1 << 0;
const alloc_resized: u64 = 1 << 1;
const alloc_freed: u64 = 1 << 2;
const alloc_uninitialized: u64 = 1 << 3;
const alloc_zeroed: u64 = 1 << 4;
const alloc_aligned: u64 = 1 << 5;

// `captures` says what a function may keep of a pointer, in two halves: what it may keep for itself and what it may
// return. The bits of a half are whether the pointer is null, where it points, the right to read through it and the
// right to write through it.
pub const captures_none: u64 = 0x00;
/// Where the pointer points, and nothing that lets it be used.
pub const captures_address: u64 = 0x33;
/// Where the pointer points, and the right to read through it.
pub const captures_read_only: u64 = 0x77;

/// What makes a function one of the allocator's for LLVM, which then knows that memory from it is new, how large
/// it is and that a pair of an allocation and its release may go.
fn allocating(l: *const Lowering, value: llvm.LLVMValueRef, attrs: *const schema.FnAttrs) codegen.Error!void {
    const on: Attributed = .{ .function = value };
    const allocates = has(attrs, .allocator) or has(attrs, .allocator_zeroed);
    const reallocates = has(attrs, .reallocator);
    const frees = has(attrs, .deallocator);
    if (!allocates and !reallocates and !frees) return;

    // The attributes below name parameters by their place: the size and the alignment, after the pointer where
    // there is one.
    const needed: c_uint = if (reallocates) 4 else if (allocates) 2 else 1;
    if (llvm.LLVMCountParams(value) < needed) {
        return l.malformed("an allocator function takes {d} values where it needs {d}", .{ llvm.LLVMCountParams(value), needed });
    }
    add(on, function_index, stringAttribute(l, "alloc-family", "__rust_alloc"));
    if (allocates) {
        if (attrs.alloc_zeroed_variant) |name| add(on, function_index, stringAttribute(l, "alloc-variant-zeroed", name));
        set(l, on, 2, "allocalign");
        add(on, function_index, enumAttribute(l, "allocsize", allocSize(0)));
        const contents = if (has(attrs, .allocator)) alloc_uninitialized else alloc_zeroed;
        add(on, function_index, enumAttribute(l, "allockind", alloc_new | alloc_aligned | contents));
        set(l, on, llvm.LLVMAttributeReturnIndex, "noalias");
    }
    if (reallocates) {
        add(on, function_index, enumAttribute(l, "allockind", alloc_resized | alloc_aligned));
        set(l, on, 1, "allocptr");
        set(l, on, 3, "allocalign");
        add(on, function_index, enumAttribute(l, "allocsize", allocSize(3)));
        set(l, on, llvm.LLVMAttributeReturnIndex, "noalias");
    }
    if (frees) {
        add(on, function_index, enumAttribute(l, "allockind", alloc_freed));
        set(l, on, 1, "allocptr");
        // The right to use the pointer ends with the call, so no copy of it is good for anything afterwards.
        add(on, 1, enumAttribute(l, "captures", captures_address));
    }
}

/// `allocsize` for a size that is one argument, counted from zero: the upper half names it, and the lower half is
/// LLVM's mark for no second argument to multiply it by.
fn allocSize(argument: u32) u64 {
    return @as(u64, argument) << 32 | std.math.maxInt(u32);
}

/// LLVM's name for a target feature rustc names differently, with the features rustc ties to it; no name at all for
/// a feature this LLVM does not have.
const Renamed = struct {
    rust: []const u8,
    llvm: []const []const u8,
};

const aarch64_features = [_]Renamed{
    .{ .rust = "rcpc2", .llvm = &.{"rcpc-immo"} },
    .{ .rust = "dpb", .llvm = &.{"ccpp"} },
    .{ .rust = "dpb2", .llvm = &.{"ccdp"} },
    .{ .rust = "frintts", .llvm = &.{"fptoint"} },
    .{ .rust = "fcma", .llvm = &.{"complxnum"} },
    .{ .rust = "pmuv3", .llvm = &.{"perfmon"} },
    .{ .rust = "paca", .llvm = &.{"pauth"} },
    .{ .rust = "pacg", .llvm = &.{"pauth"} },
    .{ .rust = "flagm2", .llvm = &.{"altnzcv"} },
    .{ .rust = "neon", .llvm = &.{ "neon", "fp-armv8" } },
    .{ .rust = "fhm", .llvm = &.{"fp16fml"} },
    .{ .rust = "fp16", .llvm = &.{"fullfp16"} },
    .{ .rust = "fpmr", .llvm = &.{} },
    .{ .rust = "tme", .llvm = &.{} },
};

const x86_features = [_]Renamed{
    .{ .rust = "sse4.2", .llvm = &.{ "sse4.2", "crc32" } },
    .{ .rust = "pclmulqdq", .llvm = &.{"pclmul"} },
    .{ .rust = "rdrand", .llvm = &.{"rdrnd"} },
    .{ .rust = "bmi1", .llvm = &.{"bmi"} },
    .{ .rust = "cmpxchg16b", .llvm = &.{"cx16"} },
    .{ .rust = "lahfsahf", .llvm = &.{"sahf"} },
    .{ .rust = "apxf", .llvm = &.{ "egpr", "push2pop2", "ppx", "ndd", "ccmp", "cf", "nf", "zu" } },
};

/// The features a function is compiled with, for LLVM: those of the whole compilation, then those the function
/// turns on for itself. Nothing when there are none, which leaves the function with what its CPU has.
fn targetFeatures(l: *const Lowering, of_function: []const []const u8) codegen.Error!?[]const u8 {
    const renamed: []const Renamed = switch (target.archOf(l.source.target.llvm_target) orelse return null) {
        .aarch64 => &aarch64_features,
        .x86_64 => &x86_features,
    };
    var features: std.ArrayList(u8) = .empty;
    try features.appendSlice(l.arena, l.source.target.features);
    for (of_function) |feature| {
        const names: []const []const u8 = for (renamed) |entry| {
            if (std.mem.eql(u8, entry.rust, feature)) break entry.llvm;
        } else &.{feature};
        for (names) |name| {
            if (features.items.len != 0) try features.append(l.arena, ',');
            try features.append(l.arena, '+');
            try features.appendSlice(l.arena, name);
        }
    }
    return if (features.items.len == 0) null else features.items;
}

// Symbols

pub const Role = enum { declaration, definition };

/// Tells LLVM that a symbol is a part of what is being linked, where rustc tells it: such a symbol is reached
/// directly, not through the tables the dynamic linker fills.
pub fn assumeLocal(l: *const Lowering, value: llvm.LLVMValueRef, role: Role) void {
    if (!isLocal(l, value, role)) return;
    const linkage = llvm.LLVMGetLinkage(value);
    // LLVM takes these to be local without being told, and a symbol that may be missing cannot be marked the way
    // the others are.
    if (linkage == llvm.LLVMInternalLinkage or linkage == llvm.LLVMPrivateLinkage or linkage == llvm.LLVMExternalWeakLinkage) return;
    if (llvm.LLVMGetVisibility(value) != llvm.LLVMDefaultVisibility) return;
    // LLVM's C API cannot set `dso_local`. Hiding a symbol sets it, and showing the symbol again leaves it set.
    llvm.LLVMSetVisibility(value, llvm.LLVMHiddenVisibility);
    llvm.LLVMSetVisibility(value, llvm.LLVMDefaultVisibility);
}

// rustc's rule, without its case for PowerPC, which `target.zig` refuses.
fn isLocal(l: *const Lowering, value: llvm.LLVMValueRef, role: Role) bool {
    const linkage = llvm.LLVMGetLinkage(value);
    if (linkage == llvm.LLVMInternalLinkage or linkage == llvm.LLVMPrivateLinkage) return true;
    if (llvm.LLVMGetVisibility(value) != llvm.LLVMDefaultVisibility and linkage != llvm.LLVMExternalWeakLinkage) return true;

    // Nothing can take the place of what an executable defines.
    const defined = role == .definition and linkage != llvm.LLVMAvailableExternallyLinkage;
    if (l.source.all_executable and defined) return true;
    // The linker of these targets settles it for every symbol, and takes a wrong promise badly.
    if (l.source.target.is_like_darwin) return false;
    if (l.source.target.relocation_model == .pie and role == .definition) return true;
    // A thread-local variable is reached through the thread, whatever defines it.
    if (llvm.LLVMIsAGlobalVariable(value) != null and llvm.LLVMIsThreadLocal(value) != 0) return false;
    if (l.source.direct_access_external_data) |direct| return direct;
    return l.source.target.relocation_model == .static;
}

/// Keeps globals in the object file although nothing in it uses them. `name` is `llvm.used`, which the linker has
/// to keep too, or `llvm.compiler.used`, which only LLVM has to.
pub fn keep(l: *const Lowering, name: [:0]const u8, values: []llvm.LLVMValueRef) void {
    if (values.len == 0) return;
    const list = llvm.LLVMConstArray2(llvm.LLVMPointerTypeInContext(l.context, 0), values.ptr, values.len);
    const global = llvm.LLVMAddGlobal(l.module, llvm.LLVMTypeOf(list), name);
    llvm.LLVMSetInitializer(global, list);
    llvm.LLVMSetLinkage(global, llvm.LLVMAppendingLinkage);
    llvm.LLVMSetSection(global, "llvm.metadata");
}

// The module

/// How LLVM settles a flag two modules disagree on when it links them, by LLVM's numbers.
const Merged = enum(u32) { warning = 2, max = 7, min = 8 };

/// What the parts of LLVM that have no function to read attributes from go by: how position-independent the code
/// is, and what the functions LLVM makes up itself are to have.
pub fn ofModule(l: *const Lowering) void {
    const relocation = l.source.target.relocation_model;
    if (relocation == .pic or relocation == .pie) {
        moduleFlag(l, .min, "PIC Level", 2);
        // Code that only ever goes into an executable may assume more than code a library may hold.
        if (relocation == .pie or l.source.all_executable) moduleFlag(l, .max, "PIE Level", 2);
    }
    if (!l.source.needs_plt) moduleFlag(l, .warning, "RtLibUseGOT", 1);
    switch (l.source.unwind_tables) {
        .none => {},
        .sync => moduleFlag(l, .max, "uwtable", 1),
        .async => moduleFlag(l, .max, "uwtable", 2),
    }
    switch (l.source.frame_pointer) {
        .may_omit => {},
        .non_leaf => moduleFlag(l, .max, "frame-pointer", 1),
        .always => moduleFlag(l, .max, "frame-pointer", 2),
    }
    if (l.source.debug) |*debug| {
        moduleFlag(l, .max, "Dwarf Version", debug.dwarf_version);
        // Without the version of the metadata LLVM takes the debug info for one it no longer reads, and drops it.
        moduleFlag(l, .warning, "Debug Info Version", llvm.LLVMDebugMetadataVersion());
    }
}

/// Written as the metadata a module flag is: the C API's own call for it has neither `min` nor `max`.
fn moduleFlag(l: *const Lowering, merged: Merged, key: []const u8, value: u32) void {
    const int = llvm.LLVMInt32TypeInContext(l.context);
    var entry = [_]llvm.LLVMMetadataRef{
        llvm.LLVMValueAsMetadata(llvm.LLVMConstInt(int, @backingInt(merged), 0)),
        llvm.LLVMMDStringInContext2(l.context, key.ptr, key.len),
        llvm.LLVMValueAsMetadata(llvm.LLVMConstInt(int, value, 0)),
    };
    const node = llvm.LLVMMDNodeInContext2(l.context, &entry, entry.len);
    llvm.LLVMAddNamedMetadataOperand(l.module, "llvm.module.flags", llvm.LLVMMetadataAsValue(l.context, node));
}
