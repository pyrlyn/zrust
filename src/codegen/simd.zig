//! Calls of the `simd_*` intrinsics: operations on whole SIMD vectors.
//!
//! A SIMD value lives in memory like any other value that is not a scalar. An operation loads its operands as LLVM
//! vectors, computes, and stores the result into its destination, as rustc's LLVM backend does in
//! `rustc_codegen_llvm/src/intrinsic.rs` (`generic_simd_intrinsic`).
//!
//! The lanes of a vector are those of its layout where that is a vector. A packed vector whose lane count is no power
//! of two (`std::simd::Simd<u8, 3>`) has the layout of an aggregate, as many bytes as its lanes take; its lanes are
//! those of its type, and it is loaded and stored as an LLVM vector of them all the same, which is what rustc does.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const zrmir = @import("../zrmir.zig");
const consts = @import("consts.zig");
const function = @import("function.zig");
const types = @import("types.zig");

const Function = function.Function;
const Call = @FieldType(schema.TerminatorKind, "call");

/// The `simd_*` intrinsics lowered here, by the names rustc has for them.
const Known = enum {
    simd_add,
    simd_sub,
    simd_mul,
    simd_div,
    simd_rem,
    simd_shl,
    simd_shr,
    simd_funnel_shl,
    simd_funnel_shr,
    simd_and,
    simd_or,
    simd_xor,
    simd_saturating_add,
    simd_saturating_sub,
    simd_neg,
    simd_fabs,
    simd_minimum_number_nsz,
    simd_maximum_number_nsz,
    simd_eq,
    simd_ne,
    simd_lt,
    simd_le,
    simd_gt,
    simd_ge,
    simd_select,
    simd_select_bitmask,
    simd_bitmask,
    simd_extract,
    simd_extract_dyn,
    simd_insert,
    simd_insert_dyn,
    simd_shuffle,
    simd_cast,
    simd_as,
    simd_splat,
    simd_reduce_and,
    simd_reduce_or,
    simd_reduce_xor,
    simd_reduce_max,
    simd_reduce_min,
    simd_reduce_add_unordered,
    simd_reduce_mul_unordered,
    simd_reduce_add_ordered,
    simd_reduce_mul_ordered,
    simd_reduce_all,
    simd_reduce_any,
    simd_ctpop,
    simd_ctlz,
    simd_cttz,
    simd_bswap,
    simd_bitreverse,
};

/// Whether `name` is an intrinsic this file lowers.
pub fn handles(name: []const u8) bool {
    return std.meta.stringToEnum(Known, name) != null;
}

/// A vector loaded from memory, with the scalar its elements are.
const Vector = struct {
    value: llvm.LLVMValueRef,
    element: schema.Scalar,
    count: u64,
};

/// The width in bits of a byte, which a bitmask of a vector of fewer than this many elements is padded to.
const bits_per_byte = 8;

pub fn lower(f: *Function, call: *const Call, name: []const u8) codegen.Error!void {
    const l = f.l;
    const b = l.builder;
    const known = std.meta.stringToEnum(Known, name) orelse return l.unsupported("the intrinsic `{s}`", .{name});
    const destination = try f.placeOf(&call.destination);
    const args = call.args;

    switch (known) {
        .simd_add, .simd_sub, .simd_mul, .simd_div, .simd_rem, .simd_shl, .simd_shr, .simd_and, .simd_or, .simd_xor, .simd_saturating_add, .simd_saturating_sub => {
            try expectArgs(f, name, args, 2);
            const x = try load(f, &args[0]);
            const y = try load(f, &args[1]);
            try store(f, destination, try arithmetic(f, known, x, y));
        },
        .simd_funnel_shl, .simd_funnel_shr => {
            try expectArgs(f, name, args, 3);
            const high = try load(f, &args[0]);
            const low = try load(f, &args[1]);
            const shift = try load(f, &args[2]);
            if (high.element.primitive != .int) return l.unsupported("`{s}` on vectors that are not integers", .{name});
            const ty = llvm.LLVMTypeOf(high.value);
            const intrinsic = if (known == .simd_funnel_shl) "llvm.fshl" else "llvm.fshr";
            try store(f, destination, l.callIntrinsic(intrinsic, &.{ty}, &.{ high.value, low.value, shift.value }));
        },
        .simd_neg => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            const value = switch (x.element.primitive) {
                .float => llvm.LLVMBuildFNeg(b, x.value, ""),
                else => llvm.LLVMBuildNeg(b, x.value, ""),
            };
            try store(f, destination, value);
        },
        .simd_fabs => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            if (x.element.primitive != .float) return l.unsupported("`{s}` on vectors that are not floats", .{name});
            const ty = llvm.LLVMTypeOf(x.value);
            try store(f, destination, l.callIntrinsic("llvm.fabs", &.{ty}, &.{x.value}));
        },
        .simd_minimum_number_nsz, .simd_maximum_number_nsz => {
            try expectArgs(f, name, args, 2);
            const x = try load(f, &args[0]);
            const y = try load(f, &args[1]);
            if (x.element.primitive != .float) return l.unsupported("`{s}` on vectors that are not floats", .{name});
            const ty = llvm.LLVMTypeOf(x.value);
            const intrinsic = if (known == .simd_minimum_number_nsz) "llvm.minimumnum" else "llvm.maximumnum";
            try store(f, destination, l.callIntrinsic(intrinsic, &.{ty}, &.{ x.value, y.value }));
        },
        .simd_eq, .simd_ne, .simd_lt, .simd_le, .simd_gt, .simd_ge => {
            try expectArgs(f, name, args, 2);
            const x = try load(f, &args[0]);
            const y = try load(f, &args[1]);
            const bits = try compare(f, known, x, y);
            // A lane that compares true is all ones in the mask the caller gets, as wide as its own elements.
            try store(f, destination, llvm.LLVMBuildSExt(b, bits, try vectorAt(f, destination), ""));
        },
        .simd_select => {
            try expectArgs(f, name, args, 3);
            const mask = try load(f, &args[0]);
            const x = try load(f, &args[1]);
            const y = try load(f, &args[2]);
            try store(f, destination, llvm.LLVMBuildSelect(b, try lanes(f, mask), x.value, y.value, ""));
        },
        .simd_select_bitmask => {
            try expectArgs(f, name, args, 3);
            const bitmask = try f.scalarOf(&args[0], .int);
            const x = try load(f, &args[1]);
            const y = try load(f, &args[2]);
            const count: c_uint = @intCast(x.count);
            const narrow = llvm.LLVMBuildTrunc(b, bitmask.value, llvm.LLVMIntTypeInContext(l.context, count), "");
            const mask = llvm.LLVMBuildBitCast(b, narrow, llvm.LLVMVectorType(llvm.LLVMInt1TypeInContext(l.context), count), "");
            try store(f, destination, llvm.LLVMBuildSelect(b, mask, x.value, y.value, ""));
        },
        .simd_bitmask => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            const count: c_uint = @intCast(x.count);
            const bits = llvm.LLVMBuildBitCast(b, try lanes(f, x), llvm.LLVMIntTypeInContext(l.context, count), "");
            try storeBitmask(f, destination, bits, count);
        },
        .simd_extract, .simd_extract_dyn => {
            try expectArgs(f, name, args, 2);
            const x = try load(f, &args[0]);
            const index = try f.scalarOf(&args[1], .int);
            const element = llvm.LLVMBuildExtractElement(b, x.value, index.value, "");
            try f.write(destination, .{ .scalar = .{ .value = types.toImmediate(l, element, x.element), .kind = x.element } });
        },
        .simd_insert, .simd_insert_dyn => {
            try expectArgs(f, name, args, 3);
            const x = try load(f, &args[0]);
            const index = try f.scalarOf(&args[1], .int);
            const element = try f.scalarOf(&args[2], null);
            const inserted = llvm.LLVMBuildInsertElement(b, x.value, types.toMemory(l, element.value, element.kind), index.value, "");
            try store(f, destination, inserted);
        },
        .simd_shuffle => {
            try expectArgs(f, name, args, 3);
            const x = try load(f, &args[0]);
            const y = try load(f, &args[1]);
            try store(f, destination, llvm.LLVMBuildShuffleVector(b, x.value, y.value, try shuffleMask(f, &args[2], destination), ""));
        },
        .simd_cast, .simd_as => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            try store(f, destination, try convert(f, known, x, destination));
        },
        .simd_splat => {
            try expectArgs(f, name, args, 1);
            const element = try f.scalarOf(&args[0], null);
            const ty = try vectorAt(f, destination);
            const one = llvm.LLVMBuildInsertElement(b, llvm.LLVMGetPoison(ty), types.toMemory(l, element.value, element.kind), llvm.LLVMConstInt(llvm.LLVMInt32TypeInContext(l.context), 0, 0), "");
            const zeros = llvm.LLVMConstNull(llvm.LLVMVectorType(llvm.LLVMInt32TypeInContext(l.context), llvm.LLVMGetVectorSize(ty)));
            try store(f, destination, llvm.LLVMBuildShuffleVector(b, one, llvm.LLVMGetPoison(ty), zeros, ""));
        },
        .simd_reduce_and, .simd_reduce_or, .simd_reduce_xor, .simd_reduce_max, .simd_reduce_min, .simd_reduce_add_unordered, .simd_reduce_mul_unordered => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            const reduced = try reduce(f, known, x);
            try f.write(destination, .{ .scalar = .{ .value = reduced, .kind = x.element } });
        },
        .simd_reduce_add_ordered, .simd_reduce_mul_ordered => {
            try expectArgs(f, name, args, 2);
            const x = try load(f, &args[0]);
            const start = try f.scalarOf(&args[1], null);
            const ty = llvm.LLVMTypeOf(x.value);
            const add = known == .simd_reduce_add_ordered;
            const reduced = switch (x.element.primitive) {
                // Strictly in order, from the first lane on, starting with the value given.
                .float => l.callIntrinsic(if (add) "llvm.vector.reduce.fadd" else "llvm.vector.reduce.fmul", &.{ty}, &.{ start.value, x.value }),
                // Integer arithmetic wraps the same in any order.
                .int => integer: {
                    const lanes_reduced = l.callIntrinsic(if (add) "llvm.vector.reduce.add" else "llvm.vector.reduce.mul", &.{ty}, &.{x.value});
                    break :integer if (add) llvm.LLVMBuildAdd(b, lanes_reduced, start.value, "") else llvm.LLVMBuildMul(b, lanes_reduced, start.value, "");
                },
                else => return l.unsupported("`{s}` on vectors of `{s}`", .{ name, @tagName(x.element.primitive) }),
            };
            try f.write(destination, .{ .scalar = .{ .value = reduced, .kind = x.element } });
        },
        .simd_reduce_all, .simd_reduce_any => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            const reducer = if (known == .simd_reduce_all) "llvm.vector.reduce.and" else "llvm.vector.reduce.or";
            const bits = try lanes(f, x);
            const reduced = l.callIntrinsic(reducer, &.{llvm.LLVMTypeOf(bits)}, &.{bits});
            try f.write(destination, .{ .scalar = .{ .value = reduced, .kind = types.boolean } });
        },
        .simd_ctpop, .simd_ctlz, .simd_cttz, .simd_bswap, .simd_bitreverse => {
            try expectArgs(f, name, args, 1);
            const x = try load(f, &args[0]);
            const ty = llvm.LLVMTypeOf(x.value);
            const poison_on_zero = llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), 0, 0);
            const value = switch (known) {
                .simd_ctpop => l.callIntrinsic("llvm.ctpop", &.{ty}, &.{x.value}),
                .simd_ctlz => l.callIntrinsic("llvm.ctlz", &.{ty}, &.{ x.value, poison_on_zero }),
                .simd_cttz => l.callIntrinsic("llvm.cttz", &.{ty}, &.{ x.value, poison_on_zero }),
                // One byte is its own reverse, and LLVM has no `bswap` for it.
                .simd_bswap => if (types.bits(l, x.element) == bits_per_byte) x.value else l.callIntrinsic("llvm.bswap", &.{ty}, &.{x.value}),
                .simd_bitreverse => l.callIntrinsic("llvm.bitreverse", &.{ty}, &.{x.value}),
                else => unreachable,
            };
            try store(f, destination, value);
        },
    }
    _ = if (call.target) |target| llvm.LLVMBuildBr(b, f.blocks[target.index()]) else llvm.LLVMBuildUnreachable(b);
}

fn expectArgs(f: *Function, name: []const u8, args: []const schema.Operand, count: usize) codegen.Error!void {
    if (args.len != count) return f.l.malformed("`{s}` is passed {d} values", .{ name, args.len });
}

/// An operand that is a SIMD vector, loaded as one LLVM value.
fn load(f: *Function, operand: *const schema.Operand) codegen.Error!Vector {
    const l = f.l;
    const place = switch (try f.read(operand)) {
        .memory => |place| place,
        else => return l.malformed("a SIMD operation on a value that is not a vector", .{}),
    };
    const repr = lanesAt(f, place) orelse return l.malformed("a SIMD operation on a value that is not a vector", .{});
    const ty = try types.vectorOf(l, repr);
    // Nothing checks a layout that is a vector against its size before this, and the load reads every lane.
    if (types.storeSize(l, ty) > place.layout.size) return l.malformed("a vector of more lanes than its type has bytes for", .{});
    const loaded = llvm.LLVMBuildLoad2(l.builder, ty, place.address.pointer, "");
    llvm.LLVMSetAlignment(loaded, @intCast(place.address.alignment));
    return .{ .value = loaded, .element = repr.element, .count = repr.count };
}

/// The lanes of the SIMD value a place holds, null for a place that holds something else.
fn lanesAt(f: *Function, place: function.Place) ?@FieldType(schema.ValueRepr, "vector") {
    return zrmir.simdLanes(f.l.source, place.ty, place.layout);
}

/// The LLVM vector the SIMD value of a place is computed with.
fn vectorAt(f: *Function, place: function.Place) codegen.Error!llvm.LLVMTypeRef {
    const repr = lanesAt(f, place) orelse return f.l.malformed("a SIMD operation that gives something that is not a vector", .{});
    return types.vectorOf(f.l, repr);
}

fn store(f: *Function, into: function.Place, value: llvm.LLVMValueRef) codegen.Error!void {
    const l = f.l;
    if (lanesAt(f, into) == null) return l.malformed("a SIMD operation that gives something that is not a vector", .{});
    // A layout that is a vector is padded as LLVM pads the vector. One that is not holds the lanes alone, and those
    // are all the bytes a store of an LLVM vector writes.
    const ty = llvm.LLVMTypeOf(value);
    const size = if (into.layout.repr == .vector) types.allocSize(l, ty) else types.storeSize(l, ty);
    if (size != into.layout.size) {
        return l.malformed("a SIMD operation gives a vector of another size than its destination", .{});
    }
    const stored = llvm.LLVMBuildStore(l.builder, value, into.address.pointer);
    llvm.LLVMSetAlignment(stored, @intCast(into.address.alignment));
}

/// One bit per lane of a mask: set where the lane's most significant bit is, which is how rustc reads a mask.
fn lanes(f: *Function, mask: Vector) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    if (mask.element.primitive != .int) return l.malformed("a SIMD mask whose lanes are not integers", .{});
    return llvm.LLVMBuildICmp(l.builder, llvm.LLVMIntSLT, mask.value, llvm.LLVMConstNull(llvm.LLVMTypeOf(mask.value)), "");
}

/// A bitmask of `count` lanes written into its destination: an integer, or an array of bytes, wide enough for it.
fn storeBitmask(f: *Function, into: function.Place, bits: llvm.LLVMValueRef, count: c_uint) codegen.Error!void {
    const l = f.l;
    const width: c_uint = @intCast(into.layout.size * bits_per_byte);
    if (width < count) return l.malformed("a bitmask of {d} lanes in {d} bits", .{ count, width });
    const wide = llvm.LLVMBuildZExt(l.builder, bits, llvm.LLVMIntTypeInContext(l.context, width), "");
    const stored = llvm.LLVMBuildStore(l.builder, wide, into.address.pointer);
    llvm.LLVMSetAlignment(stored, @intCast(into.address.alignment));
}

fn arithmetic(f: *Function, known: Known, x: Vector, y: Vector) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    const b = l.builder;
    switch (x.element.primitive) {
        .float => return switch (known) {
            .simd_add => llvm.LLVMBuildFAdd(b, x.value, y.value, ""),
            .simd_sub => llvm.LLVMBuildFSub(b, x.value, y.value, ""),
            .simd_mul => llvm.LLVMBuildFMul(b, x.value, y.value, ""),
            .simd_div => llvm.LLVMBuildFDiv(b, x.value, y.value, ""),
            .simd_rem => llvm.LLVMBuildFRem(b, x.value, y.value, ""),
            else => l.unsupported("`{s}` on vectors of floats", .{@tagName(known)}),
        },
        .int => |int| return switch (known) {
            .simd_add => llvm.LLVMBuildAdd(b, x.value, y.value, ""),
            .simd_sub => llvm.LLVMBuildSub(b, x.value, y.value, ""),
            .simd_mul => llvm.LLVMBuildMul(b, x.value, y.value, ""),
            .simd_div => if (int.signed) llvm.LLVMBuildSDiv(b, x.value, y.value, "") else llvm.LLVMBuildUDiv(b, x.value, y.value, ""),
            .simd_rem => if (int.signed) llvm.LLVMBuildSRem(b, x.value, y.value, "") else llvm.LLVMBuildURem(b, x.value, y.value, ""),
            .simd_shl => llvm.LLVMBuildShl(b, x.value, y.value, ""),
            .simd_shr => if (int.signed) llvm.LLVMBuildAShr(b, x.value, y.value, "") else llvm.LLVMBuildLShr(b, x.value, y.value, ""),
            .simd_and => llvm.LLVMBuildAnd(b, x.value, y.value, ""),
            .simd_or => llvm.LLVMBuildOr(b, x.value, y.value, ""),
            .simd_xor => llvm.LLVMBuildXor(b, x.value, y.value, ""),
            .simd_saturating_add => l.callIntrinsic(if (int.signed) "llvm.sadd.sat" else "llvm.uadd.sat", &.{llvm.LLVMTypeOf(x.value)}, &.{ x.value, y.value }),
            .simd_saturating_sub => l.callIntrinsic(if (int.signed) "llvm.ssub.sat" else "llvm.usub.sat", &.{llvm.LLVMTypeOf(x.value)}, &.{ x.value, y.value }),
            else => unreachable,
        },
        else => return l.unsupported("`{s}` on vectors of `{s}`", .{ @tagName(known), @tagName(x.element.primitive) }),
    }
}

/// The lanes where a comparison holds, one bit each.
fn compare(f: *Function, known: Known, x: Vector, y: Vector) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    const b = l.builder;
    switch (x.element.primitive) {
        .float => {
            // An ordered comparison is false where a lane is NaN, except `ne`, which is true there.
            const predicate: llvm.LLVMRealPredicate = switch (known) {
                .simd_eq => llvm.LLVMRealOEQ,
                .simd_ne => llvm.LLVMRealUNE,
                .simd_lt => llvm.LLVMRealOLT,
                .simd_le => llvm.LLVMRealOLE,
                .simd_gt => llvm.LLVMRealOGT,
                .simd_ge => llvm.LLVMRealOGE,
                else => unreachable,
            };
            return llvm.LLVMBuildFCmp(b, predicate, x.value, y.value, "");
        },
        .int, .pointer => {
            const signed = switch (x.element.primitive) {
                .int => |int| int.signed,
                else => false,
            };
            const predicate: llvm.LLVMIntPredicate = switch (known) {
                .simd_eq => llvm.LLVMIntEQ,
                .simd_ne => llvm.LLVMIntNE,
                .simd_lt => if (signed) llvm.LLVMIntSLT else llvm.LLVMIntULT,
                .simd_le => if (signed) llvm.LLVMIntSLE else llvm.LLVMIntULE,
                .simd_gt => if (signed) llvm.LLVMIntSGT else llvm.LLVMIntUGT,
                .simd_ge => if (signed) llvm.LLVMIntSGE else llvm.LLVMIntUGE,
                else => unreachable,
            };
            return llvm.LLVMBuildICmp(b, predicate, x.value, y.value, "");
        },
        .bool => return l.malformed("a vector of `bool`", .{}),
    }
}

/// The lane indices of a shuffle, which rustc passes as a constant array of `u32`.
fn shuffleMask(f: *Function, operand: *const schema.Operand, destination: function.Place) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    const index_bytes = @sizeOf(u32);
    const memory = switch (operand.*) {
        .constant => |*constant| switch (constant.value) {
            .memory => |*memory| memory,
            .zero_sized => return l.malformed("`simd_shuffle` without lane indices", .{}),
        },
        else => return l.malformed("`simd_shuffle` with lane indices that are not a constant", .{}),
    };
    const count = (lanesAt(f, destination) orelse return l.malformed("`simd_shuffle` gives something that is not a vector", .{})).count;
    // The indices are a vector themselves, which rustc pads to a power of two where its lane count is none.
    if (memory.bytes.len / 2 < count * index_bytes) return l.malformed("`simd_shuffle` with {d} bytes of lane indices for {d} lanes", .{ memory.bytes.len / 2, count });
    const int32 = llvm.LLVMInt32TypeInContext(l.context);
    var indices: std.ArrayList(llvm.LLVMValueRef) = .empty;
    for (0..count) |lane| {
        const words = consts.integer(l, memory, lane * index_bytes, index_bytes);
        try indices.append(l.arena, llvm.LLVMConstInt(int32, words[0], 0));
    }
    return llvm.LLVMConstVector(indices.items.ptr, @intCast(indices.items.len));
}

/// Converts every lane, as `as` converts one scalar: `simd_cast` and `simd_as` differ only on floats out of range,
/// where `simd_as` saturates and `simd_cast` leaves the result undefined.
fn convert(f: *Function, known: Known, x: Vector, destination: function.Place) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    const b = l.builder;
    const to = (lanesAt(f, destination) orelse return l.malformed("a SIMD cast that gives something that is not a vector", .{})).element;
    const ty = try vectorAt(f, destination);
    const from_bits = types.bits(l, x.element);
    const to_bits = types.bits(l, to);
    return switch (x.element.primitive) {
        .int => |from_int| switch (to.primitive) {
            .int => if (from_bits == to_bits)
                x.value
            else if (from_bits > to_bits)
                llvm.LLVMBuildTrunc(b, x.value, ty, "")
            else if (from_int.signed)
                llvm.LLVMBuildSExt(b, x.value, ty, "")
            else
                llvm.LLVMBuildZExt(b, x.value, ty, ""),
            .float => if (from_int.signed) llvm.LLVMBuildSIToFP(b, x.value, ty, "") else llvm.LLVMBuildUIToFP(b, x.value, ty, ""),
            else => l.unsupported("a SIMD cast to vectors of `{s}`", .{@tagName(to.primitive)}),
        },
        .float => switch (to.primitive) {
            .float => if (from_bits == to_bits) x.value else if (from_bits > to_bits) llvm.LLVMBuildFPTrunc(b, x.value, ty, "") else llvm.LLVMBuildFPExt(b, x.value, ty, ""),
            .int => |to_int| if (known == .simd_as)
                l.callIntrinsic(if (to_int.signed) "llvm.fptosi.sat" else "llvm.fptoui.sat", &.{ ty, llvm.LLVMTypeOf(x.value) }, &.{x.value})
            else if (to_int.signed)
                llvm.LLVMBuildFPToSI(b, x.value, ty, "")
            else
                llvm.LLVMBuildFPToUI(b, x.value, ty, ""),
            else => l.unsupported("a SIMD cast to vectors of `{s}`", .{@tagName(to.primitive)}),
        },
        else => l.unsupported("a SIMD cast of vectors of `{s}`", .{@tagName(x.element.primitive)}),
    };
}

fn reduce(f: *Function, known: Known, x: Vector) codegen.Error!llvm.LLVMValueRef {
    const l = f.l;
    const ty = llvm.LLVMTypeOf(x.value);
    switch (x.element.primitive) {
        .int => |int| {
            const reducer = switch (known) {
                .simd_reduce_and => "llvm.vector.reduce.and",
                .simd_reduce_or => "llvm.vector.reduce.or",
                .simd_reduce_xor => "llvm.vector.reduce.xor",
                .simd_reduce_add_unordered => "llvm.vector.reduce.add",
                .simd_reduce_mul_unordered => "llvm.vector.reduce.mul",
                .simd_reduce_max => if (int.signed) "llvm.vector.reduce.smax" else "llvm.vector.reduce.umax",
                .simd_reduce_min => if (int.signed) "llvm.vector.reduce.smin" else "llvm.vector.reduce.umin",
                else => unreachable,
            };
            return l.callIntrinsic(reducer, &.{ty}, &.{x.value});
        },
        .float => return switch (known) {
            .simd_reduce_max => l.callIntrinsic("llvm.vector.reduce.fmax", &.{ty}, &.{x.value}),
            .simd_reduce_min => l.callIntrinsic("llvm.vector.reduce.fmin", &.{ty}, &.{x.value}),
            else => l.unsupported("`{s}` on vectors of floats", .{@tagName(known)}),
        },
        else => return l.unsupported("`{s}` on vectors of `{s}`", .{ @tagName(known), @tagName(x.element.primitive) }),
    }
}
