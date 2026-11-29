//! ZRMIR function ABIs as LLVM function signatures.
//!
//! rustc has already decided how every argument travels (`PassMode`); this only spells that decision in LLVM's terms.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const attributes = @import("attributes.zig");
const Lowering = @import("module.zig").Lowering;
const types = @import("types.zig");

/// The LLVM function of this name, added to the module without a body if it is not there yet. `fn_attrs` is what the
/// source says of the function besides how it is called.
pub fn declare(
    l: *const Lowering,
    name: []const u8,
    fn_abi: *const schema.FnAbi,
    fn_attrs: *const schema.FnAttrs,
) codegen.Error!llvm.LLVMValueRef {
    const name_z = try l.arena.dupeSentinel(u8, name, 0);
    if (llvm.LLVMGetNamedFunction(l.module, name_z)) |declared| return declared;

    const value = llvm.LLVMAddFunction(l.module, name_z, try signature(l, fn_abi));
    llvm.LLVMSetFunctionCallConv(value, try convention(l, fn_abi));
    attributes.ofDeclaration(l, value);
    passing(l, fn_abi, .{ .function = value });
    try attributes.ofItem(l, value, fn_attrs);
    attributes.assumeLocal(l, value, .declaration);
    return value;
}

/// Calls a function the way its ABI says it is called. `args` are the values LLVM is passed.
/// Where a call that may unwind goes on: the block it returns to, and the landing pad it unwinds into.
pub const Unwinding = struct {
    returned: llvm.LLVMBasicBlockRef,
    pad: llvm.LLVMBasicBlockRef,
};

pub fn call(
    l: *const Lowering,
    fn_abi: *const schema.FnAbi,
    callee: llvm.LLVMValueRef,
    args: []const llvm.LLVMValueRef,
    unwinding: ?Unwinding,
) codegen.Error!llvm.LLVMValueRef {
    const ty = try signature(l, fn_abi);
    // The C API takes a mutable pointer and changes nothing.
    const passed: [*c]llvm.LLVMValueRef = @constCast(args.ptr);
    const result = if (unwinding) |to|
        llvm.LLVMBuildInvoke2(l.builder, ty, callee, passed, @intCast(args.len), to.returned, to.pad, "")
    else
        llvm.LLVMBuildCall2(l.builder, ty, callee, passed, @intCast(args.len), "");
    llvm.LLVMSetInstructionCallConv(result, try convention(l, fn_abi));
    passing(l, fn_abi, .{ .call = result });
    return result;
}

/// How a value travels between a caller and a callee, in LLVM's terms.
pub const Passed = union(enum) {
    /// Not at all: the value has no size.
    ignore,
    direct: schema.Scalar,
    pair: Pair,
    /// In registers of this LLVM type, whatever the Rust type is made of.
    cast: llvm.LLVMTypeRef,
    indirect: Indirect,

    pub const Pair = @FieldType(schema.ValueRepr, "scalar_pair");

    /// In memory, by a pointer to it.
    pub const Indirect = struct {
        /// What the callee may take the pointer to be aligned to.
        alignment: u64,
    };
};

pub fn classify(l: *const Lowering, arg: *const schema.ArgAbi) codegen.Error!Passed {
    const layout = l.layoutOf(arg.layout);
    const name = l.typeOf(arg.ty).name;
    switch (arg.mode) {
        .ignore => return .ignore,
        .direct => return switch (layout.repr) {
            .scalar => |repr| .{ .direct = repr.scalar },
            // A SIMD value travels as one LLVM vector, which is moved through memory like the registers of a
            // `cast` pass mode.
            .vector => .{ .cast = try types.vector(l, layout) },
            else => l.unsupported("passing `{s}`, which is not a scalar, directly", .{name}),
        },
        .pair => return switch (layout.repr) {
            .scalar_pair => |pair| .{ .pair = pair },
            else => l.malformed("`{s}` is passed as a pair of scalars and is not one", .{name}),
        },
        .cast => |cast| return .{ .cast = try types.cast(l, cast) },
        .indirect => |indirect| {
            if (indirect.address_space orelse 0 != 0) return l.unsupported("passing `{s}` in another address space", .{name});
            if (indirect.mode == .amdgpu_kernel_arg) return l.unsupported("passing `{s}` as a GPU kernel argument", .{name});
            return .{ .indirect = .{ .alignment = indirect.attrs.pointee_align orelse layout.@"align" } };
        },
        .indirect_unsized => return l.unsupported("passing `{s}`, which has no size known when compiling", .{name}),
    }
}

/// The type of a function with this ABI, which is also the type a call through a pointer names.
///
/// The parameters come in the order `passing` and both ends of a call count them in: the pointer to the memory
/// of a result returned indirectly, then one or two per argument that is passed at all.
///
/// A C-variadic function has the parameters of its fixed arguments only. The ABI of one call of it also describes the
/// arguments that call passes after them, which LLVM takes as the variadic ones: the function's type is the same for
/// every call.
pub fn signature(l: *const Lowering, fn_abi: *const schema.FnAbi) codegen.Error!llvm.LLVMTypeRef {
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    var params: std.ArrayList(llvm.LLVMTypeRef) = .empty;
    const ret = switch (try classify(l, &fn_abi.ret)) {
        .ignore => llvm.LLVMVoidTypeInContext(l.context),
        .direct => |kind| try types.scalar(l, kind, .immediate),
        .pair => |pair| both: {
            var members = [_]llvm.LLVMTypeRef{ try types.scalar(l, pair.a, .immediate), try types.scalar(l, pair.b, .immediate) };
            break :both llvm.LLVMStructTypeInContext(l.context, &members, members.len, 0);
        },
        .cast => |ty| ty,
        .indirect => in_memory: {
            if (fn_abi.ret.mode.indirect.mode != .pointer) return l.malformed("a result is returned on the stack", .{});
            try params.append(l.arena, pointer);
            break :in_memory llvm.LLVMVoidTypeInContext(l.context);
        },
    };
    const fixed = if (fn_abi.c_variadic) fn_abi.args[0..@min(fn_abi.fixed_count, fn_abi.args.len)] else fn_abi.args;
    for (fixed) |*arg| switch (try classify(l, arg)) {
        .ignore => {},
        .direct => |kind| try params.append(l.arena, try types.scalar(l, kind, .immediate)),
        .pair => |pair| {
            try params.append(l.arena, try types.scalar(l, pair.a, .immediate));
            try params.append(l.arena, try types.scalar(l, pair.b, .immediate));
        },
        .cast => |ty| try params.append(l.arena, ty),
        .indirect => try params.append(l.arena, pointer),
    };
    return llvm.LLVMFunctionType(ret, params.items.ptr, @intCast(params.items.len), @intFromBool(fn_abi.c_variadic));
}

pub fn convention(l: *const Lowering, fn_abi: *const schema.FnAbi) codegen.Error!c_uint {
    return switch (fn_abi.conv) {
        // The Rust ABI is not a calling convention of its own for LLVM: its rules are all in the pass modes.
        .c, .rust => llvm.LLVMCCallConv,
        else => |other| l.unsupported("the calling convention `{s}`", .{@tagName(other)}),
    };
}

/// What LLVM is told about how values travel, on a function or on a call of it, for a signature `signature` has
/// accepted. rustc has decided all of it; this follows its LLVM backend in what is said where. What changes how a
/// value is passed is always said, and what only licenses optimizations is said when the compilation optimizes.
pub fn passing(l: *const Lowering, fn_abi: *const schema.FnAbi, on: attributes.Attributed) void {
    if (l.layoutOf(fn_abi.ret.layout).uninhabited) attributes.set(l, on, attributes.function_index, "noreturn");
    if (!fn_abi.can_unwind) attributes.set(l, on, attributes.function_index, "nounwind");

    // What a function says of the values it is given, which a call of it does not repeat.
    const declared = on == .function and l.source.opt_level != .none;
    // LLVM counts parameters from one here; zero is the return value.
    var param: c_uint = 0;
    switch (fn_abi.ret.mode) {
        .direct => |*direct| {
            argAttributes(l, on, llvm.LLVMAttributeReturnIndex, &direct.attrs);
            if (declared) switch (l.layoutOf(fn_abi.ret.layout).repr) {
                .scalar => |repr| range(l, on, llvm.LLVMAttributeReturnIndex, repr.scalar),
                else => {},
            };
        },
        .indirect => |*indirect| {
            param += 1;
            argAttributes(l, on, param, &indirect.attrs);
            attributes.add(on, param, sizeAttribute(l, "sret", &fn_abi.ret));
            if (declared) {
                // The memory of the result is the callee's to write whenever it likes, and nobody reads it if the
                // callee unwinds.
                attributes.set(l, on, param, "writable");
                attributes.set(l, on, param, "dead_on_unwind");
            }
        },
        .cast => |*cast| argAttributes(l, on, llvm.LLVMAttributeReturnIndex, &cast.attrs),
        else => {},
    }
    for (fn_abi.args) |*arg| switch (arg.mode) {
        .ignore, .indirect_unsized => {},
        .direct => |*direct| {
            param += 1;
            argAttributes(l, on, param, &direct.attrs);
            if (declared) switch (l.layoutOf(arg.layout).repr) {
                .scalar => |repr| range(l, on, param, repr.scalar),
                else => {},
            };
        },
        .pair => |*pair| {
            argAttributes(l, on, param + 1, &pair.a);
            argAttributes(l, on, param + 2, &pair.b);
            if (declared) switch (l.layoutOf(arg.layout).repr) {
                .scalar_pair => |both| {
                    range(l, on, param + 1, both.a);
                    range(l, on, param + 2, sliceLength(l, arg, both.b));
                },
                else => {},
            };
            param += 2;
        },
        // `signature` refuses the padding that would come before it.
        .cast => |*cast| {
            param += 1;
            argAttributes(l, on, param, &cast.attrs);
        },
        .indirect => |*indirect| {
            param += 1;
            argAttributes(l, on, param, &indirect.attrs);
            switch (indirect.mode) {
                .on_stack => attributes.add(on, param, sizeAttribute(l, "byval", arg)),
                // The caller has given the memory away: what is in it once the callee returns is nobody's.
                .pointer => if (declared) attributes.set(l, on, param, "dead_on_return"),
                .amdgpu_kernel_arg => {},
            }
        },
    };
}

fn argAttributes(l: *const Lowering, on: attributes.Attributed, index: c_uint, attrs: *const schema.ArgAttrs) void {
    if (has(attrs, .in_reg)) attributes.set(l, on, index, "inreg");
    if (attrs.pointee_align) |alignment| attributes.add(on, index, attributes.enumAttribute(l, "align", alignment));
    switch (attrs.ext) {
        .none => {},
        .zext => attributes.set(l, on, index, "zeroext"),
        .sext => attributes.set(l, on, index, "signext"),
    }
    if (l.source.opt_level == .none) return;

    var non_null = has(attrs, .non_null);
    // For LLVM before 23, memory that may be read through a pointer is also memory nobody frees meanwhile, which is
    // more than rustc promises of a pointer it does not say that of.
    if (attrs.pointee_size != 0 and (attributes.llvmVersion().major >= 23 or has(attrs, .no_free))) {
        const name = if (non_null) "dereferenceable" else "dereferenceable_or_null";
        attributes.add(on, index, attributes.enumAttribute(l, name, attrs.pointee_size));
        // Said by `dereferenceable` already.
        non_null = false;
    }
    if (has(attrs, .no_alias)) attributes.set(l, on, index, "noalias");
    if (non_null) attributes.set(l, on, index, "nonnull");
    if (has(attrs, .read_only)) attributes.set(l, on, index, "readonly");
    if (has(attrs, .no_undef)) attributes.set(l, on, index, "noundef");
    if (has(attrs, .writable)) attributes.set(l, on, index, "writable");
    if (has(attrs, .no_free)) attributes.set(l, on, index, "nofree");
    const captured: ?u64 = if (has(attrs, .captures_none))
        attributes.captures_none
    else if (has(attrs, .captures_address))
        attributes.captures_address
    else if (has(attrs, .captures_read_only))
        attributes.captures_read_only
    else
        null;
    if (captured) |what| attributes.add(on, index, attributes.enumAttribute(l, "captures", what));
}

fn has(attrs: *const schema.ArgAttrs, flag: schema.ArgFlag) bool {
    return std.mem.findScalarPos(schema.ArgFlag, attrs.flags, 0, flag) != null;
}

/// `sret` and `byval` name the size of the value behind the pointer, which decides where LLVM puts it.
fn sizeAttribute(l: *const Lowering, name: []const u8, arg: *const schema.ArgAbi) llvm.LLVMAttributeRef {
    const kind = llvm.LLVMGetEnumAttributeKindForName(name.ptr, name.len);
    return llvm.LLVMCreateTypeAttribute(l.context, kind, types.bytes(l, l.layoutOf(arg.layout).size));
}

/// Tells LLVM which values an integer takes, where rustc knows that it does not take them all.
fn range(l: *const Lowering, on: attributes.Attributed, index: c_uint, scalar: schema.Scalar) void {
    const bits = switch (scalar.primitive) {
        .int => |int| int.bits,
        // A `bool` is one bit for LLVM, which leaves no value to rule out; the rest are not integers.
        .bool, .float, .pointer => return,
    };
    const valid = scalar.valid_range orelse return;
    const mask: u128 = if (bits >= 128) std.math.maxInt(u128) else (@as(u128, 1) << @intCast(bits)) - 1;
    // LLVM writes a range as its first value and the one after its last, and cannot write the range of every value
    // that way.
    const after = (valid.end +% 1) & mask;
    if (valid.start == after) return;
    const lower = [_]u64{ @truncate(valid.start), @truncate(valid.start >> 64) };
    const upper = [_]u64{ @truncate(after), @truncate(after >> 64) };
    const kind = llvm.LLVMGetEnumAttributeKindForName("range", "range".len);
    attributes.add(on, index, llvm.LLVMCreateConstantRangeAttribute(l.context, kind, bits, &lower, &upper));
}

/// The scalar the length of a slice is passed as, with what its layout does not say: no slice is larger than half the
/// address space, which bounds how many elements of a size it has.
fn sliceLength(l: *const Lowering, arg: *const schema.ArgAbi, length: schema.Scalar) schema.Scalar {
    const int = switch (length.primitive) {
        .int => |int| int,
        else => return length,
    };
    if (int.signed) return length;
    const pointee = switch (l.typeOf(arg.ty).kind) {
        .ref => |ref| ref.pointee,
        else => return length,
    };
    const elem = switch (l.typeOf(pointee).kind) {
        .slice => |slice| slice.elem,
        else => return length,
    };
    const size = l.layoutOf(l.typeOf(elem).layout orelse return length).size;
    if (size == 0) return length;
    const signed_max = (@as(u128, 1) << @intCast(int.bits - 1)) - 1;
    return .{ .primitive = length.primitive, .valid_range = .{ .start = 0, .end = signed_max / size } };
}
