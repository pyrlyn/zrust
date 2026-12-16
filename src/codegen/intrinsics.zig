//! Calls of the intrinsics rustc has no body for: what such a call does is for the code generator to know.
//!
//! Each does here what rustc's LLVM backend makes of it (`rustc_codegen_ssa/src/mir/intrinsic.rs` and
//! `rustc_codegen_llvm/src/intrinsic.rs`), so that a program behaves the same whichever of the two built it.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const attributes = @import("attributes.zig");
const function = @import("function.zig");
const Lowering = @import("module.zig").Lowering;
const rvalue = @import("rvalue.zig");
const simd = @import("simd.zig");
const types = @import("types.zig");

const Function = function.Function;
const Value = rvalue.Value;

const Call = @FieldType(schema.TerminatorKind, "call");
const Intrinsic = @FieldType(schema.Callee, "intrinsic");

/// The intrinsics lowered here, by the names rustc has for them.
const Known = enum {
    abort_immediate,
    align_of_val,
    arith_offset,
    assert_inhabited,
    atomic_and,
    atomic_cxchg,
    atomic_cxchgweak,
    atomic_fence,
    atomic_load,
    atomic_max,
    atomic_min,
    atomic_nand,
    atomic_or,
    atomic_singlethreadfence,
    atomic_store,
    atomic_umax,
    atomic_umin,
    atomic_xadd,
    atomic_xchg,
    atomic_xor,
    atomic_xsub,
    bitreverse,
    black_box,
    bswap,
    caller_location,
    catch_unwind,
    compare_bytes,
    copy,
    ctlz,
    ctlz_nonzero,
    ctpop,
    cttz,
    cttz_nonzero,
    exact_div,
    ptr_mask,
    ptr_offset_from,
    ptr_offset_from_unsigned,
    raw_eq,
    saturating_add,
    saturating_sub,
    size_of_val,
    unaligned_volatile_load,
    unaligned_volatile_store,
    volatile_copy_memory,
    volatile_copy_nonoverlapping_memory,
    volatile_load,
    volatile_set_memory,
    volatile_store,
    write_bytes,
};

pub fn lower(f: *Function, call: *const Call, intrinsic: *const Intrinsic) codegen.Error!void {
    const l = f.l;
    const b = l.builder;
    const name = intrinsic.name;
    if (simd.handles(name)) return simd.lower(f, call, name);
    const known = std.meta.stringToEnum(Known, name) orelse return l.unsupported("the intrinsic `{s}`", .{name});
    const site: Site = .{ .f = f, .call = call, .intrinsic = intrinsic };
    const destination = try f.placeOf(&call.destination);

    // What the call gives back, for the ones that give a scalar. The others have written their result, or have none.
    const result: ?Value = switch (known) {
        .abort_immediate => stopped: {
            _ = try site.operands(0);
            _ = l.callIntrinsic("llvm.trap", &.{}, &.{});
            break :stopped null;
        },
        .black_box => written: {
            // The value is all a caller may rely on. Hiding where it came from, which is what the name asks an
            // optimizer for, is a hint this code generator does not take.
            const operands = try site.operands(1);
            try f.write(destination, try f.read(&operands[0]));
            break :written null;
        },
        .arith_offset => moved: {
            const operands = try site.operands(2);
            const element = try f.sized(try site.typeArg(0), "a pointer moved by a count of values");
            const from = try f.scalarOf(&operands[0], .pointer);
            const count = try f.scalarOf(&operands[1], .int);
            const kind = try site.returns(destination, .pointer);
            // The pointer may leave its allocation and the count may be anything, so nothing is promised about either.
            var bytes = llvm.LLVMBuildMul(b, count.value, llvm.LLVMConstInt(llvm.LLVMTypeOf(count.value), element.size, 0), "");
            break :moved .{ .value = llvm.LLVMBuildGEP2(b, llvm.LLVMInt8TypeInContext(l.context), from.value, &bytes, 1, ""), .kind = kind };
        },
        .caller_location => located: {
            _ = try site.operands(0);
            const location = if (call.caller_location) |*location| location else {
                return l.malformed("`caller_location` without the location to give", .{});
            };
            const kind = try site.returns(destination, .pointer);
            break :located .{ .value = try f.locationOf(location), .kind = kind };
        },
        .catch_unwind => caught: {
            const operands = try site.operands(3);
            const try_fn = try f.scalarOf(&operands[0], .pointer);
            const data = try f.scalarOf(&operands[1], .pointer);
            const catch_fn = try f.scalarOf(&operands[2], .pointer);
            const kind = try site.returns(destination, .bool);
            if (l.source.panic_strategy != .unwind) {
                // Nothing unwinds in such a program, so there is nothing to catch.
                var tried = [_]llvm.LLVMValueRef{data.value};
                _ = llvm.LLVMBuildCall2(b, tryFnType(l), try_fn.value, &tried, tried.len, "");
                break :caught .{ .value = llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), 0, 0), .kind = kind };
            }
            const trying = try rustTry(l);
            var args = [_]llvm.LLVMValueRef{ try_fn.value, data.value, catch_fn.value };
            const thrown = llvm.LLVMBuildCall2(b, llvm.LLVMGlobalGetValueType(trying), trying, &args, args.len, "");
            break :caught .{ .value = thrown, .kind = kind };
        },
        .assert_inhabited => checked: {
            _ = try site.operands(0);
            const ty = try site.typeArg(0);
            // rustc has the call panic with the name of the type, through a function no MIR names.
            if ((try f.laidOut(ty, "a value")).uninhabited) {
                return l.unsupported("`assert_inhabited` of `{f}`, a type without values", .{l.typeLabel(ty)});
            }
            break :checked null;
        },
        .size_of_val, .align_of_val => measured: {
            const operands = try site.operands(1);
            const ty = try site.typeArg(0);
            const carried: ?Value = switch (try f.read(&operands[0])) {
                .scalar => null,
                .memory => |wide| switch (wide.layout.repr) {
                    .scalar_pair => |pair| (try f.loadPair(wide.address, pair))[1],
                    else => return l.malformed("`{s}` of a value that is no pointer", .{name}),
                },
                .nothing => return l.malformed("`{s}` of a value without a size", .{name}),
            };
            const size, const alignment = try sizeAndAlign(f, ty, carried);
            const kind = try site.returns(destination, .int);
            break :measured .{ .value = if (known == .size_of_val) size else alignment, .kind = kind };
        },
        .ctlz, .ctlz_nonzero, .cttz, .cttz_nonzero, .ctpop, .bswap, .bitreverse => counted: {
            const operands = try site.operands(1);
            const x = try f.scalarOf(&operands[0], .int);
            const ty = llvm.LLVMTypeOf(x.value);
            const from = x.kind.primitive.int.bits;
            const value = switch (known) {
                .ctlz, .ctlz_nonzero, .cttz, .cttz_nonzero => zeros: {
                    // Whether a zero gives a count nobody may rely on, which is what the `nonzero` ones promise
                    // never to be asked.
                    const zero_is_poison = llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), @intFromBool(known == .ctlz_nonzero or known == .cttz_nonzero), 0);
                    const counter = if (known == .ctlz or known == .ctlz_nonzero) "llvm.ctlz" else "llvm.cttz";
                    break :zeros l.callIntrinsic(counter, &.{ty}, &.{ x.value, zero_is_poison });
                },
                .ctpop => l.callIntrinsic("llvm.ctpop", &.{ty}, &.{x.value}),
                // One byte is its own reverse, and LLVM has no `bswap` for it.
                .bswap => if (from == 8) x.value else l.callIntrinsic("llvm.bswap", &.{ty}, &.{x.value}),
                .bitreverse => l.callIntrinsic("llvm.bitreverse", &.{ty}, &.{x.value}),
                else => unreachable,
            };
            // A count is a `u32` whatever it was counted in.
            const kind = try site.returns(destination, .int);
            break :counted .{ .value = rvalue.resize(l, value, from, kind.primitive.int.bits, false), .kind = kind };
        },
        .ptr_mask => masked: {
            const operands = try site.operands(2);
            const pointer = try f.scalarOf(&operands[0], .pointer);
            const mask = try f.scalarOf(&operands[1], .int);
            const kind = try site.returns(destination, .pointer);
            const value = l.callIntrinsic("llvm.ptrmask", &.{ llvm.LLVMTypeOf(pointer.value), llvm.LLVMTypeOf(mask.value) }, &.{ pointer.value, mask.value });
            break :masked .{ .value = value, .kind = kind };
        },
        .saturating_add, .saturating_sub => saturated: {
            const operands = try site.operands(2);
            const x = try f.scalarOf(&operands[0], .int);
            const y = try f.scalarOf(&operands[1], .int);
            const signed = x.kind.primitive.int.signed;
            const intrinsic_name = if (known == .saturating_add)
                (if (signed) "llvm.sadd.sat" else "llvm.uadd.sat")
            else
                (if (signed) "llvm.ssub.sat" else "llvm.usub.sat");
            const kind = try site.returns(destination, .int);
            break :saturated .{ .value = l.callIntrinsic(intrinsic_name, &.{llvm.LLVMTypeOf(x.value)}, &.{ x.value, y.value }), .kind = kind };
        },
        .volatile_load, .unaligned_volatile_load => read: {
            const operands = try site.operands(1);
            const layout = try f.sized(try site.typeArg(0), "a volatile read");
            const src = try f.scalarOf(&operands[0], .pointer);
            if (layout.size != destination.layout.size) return l.malformed("`{s}` of {d} bytes into a place of {d}", .{ name, layout.size, destination.layout.size });
            const from: function.Address = .{ .pointer = src.value, .alignment = if (known == .volatile_load) layout.@"align" else 1 };
            switch (destination.layout.repr) {
                // As rustc does: a volatile load of the value, then a plain store where the call puts it.
                .scalar => |repr| {
                    const loaded = llvm.LLVMBuildLoad2(b, try types.scalar(l, repr.scalar, .memory), from.pointer, "");
                    llvm.LLVMSetAlignment(loaded, @intCast(from.alignment));
                    llvm.LLVMSetVolatile(loaded, 1);
                    try f.write(destination, .{ .scalar = .{ .value = types.toImmediate(l, loaded, repr.scalar), .kind = repr.scalar } });
                },
                else => volatileCopy(l, destination.address.pointer, from.pointer, layout.size),
            }
            break :read null;
        },
        .volatile_store, .unaligned_volatile_store => written: {
            const operands = try site.operands(2);
            const layout = try f.sized(try site.typeArg(0), "a volatile write");
            const dst = try f.scalarOf(&operands[0], .pointer);
            const alignment: u64 = if (known == .volatile_store) layout.@"align" else 1;
            switch (try f.read(&operands[1])) {
                .nothing => {},
                .scalar => |value| {
                    const stored = llvm.LLVMBuildStore(b, types.toMemory(l, value.value, value.kind), dst.value);
                    llvm.LLVMSetAlignment(stored, @intCast(alignment));
                    llvm.LLVMSetVolatile(stored, 1);
                },
                .memory => |from| {
                    if (from.layout.size != layout.size) return l.malformed("`{s}` of a value of {d} bytes as one of {d}", .{ name, from.layout.size, layout.size });
                    volatileCopy(l, dst.value, from.address.pointer, layout.size);
                },
            }
            break :written null;
        },
        .exact_div => divided: {
            const operands = try site.operands(2);
            const x = try f.scalarOf(&operands[0], .int);
            const y = try f.scalarOf(&operands[1], .int);
            const kind = try site.returns(destination, .int);
            // The caller promises no remainder, no zero divisor and no overflow, as `exactsdiv`/`exactudiv` do.
            const value = if (x.kind.primitive.int.signed)
                llvm.LLVMBuildExactSDiv(b, x.value, y.value, "")
            else
                llvm.LLVMBuildExactUDiv(b, x.value, y.value, "");
            break :divided .{ .value = value, .kind = kind };
        },
        .ptr_offset_from, .ptr_offset_from_unsigned => distance: {
            const operands = try site.operands(2);
            const element = try f.sized(try site.typeArg(0), "the distance between two values");
            const word = types.pointerSized(l);
            const to = llvm.LLVMBuildPtrToInt(b, (try f.scalarOf(&operands[0], .pointer)).value, word, "");
            const from = llvm.LLVMBuildPtrToInt(b, (try f.scalarOf(&operands[1], .pointer)).value, word, "");
            const size = llvm.LLVMConstInt(word, element.size, 0);
            const kind = try site.returns(destination, .int);
            break :distance .{
                // The caller promises that the bytes between the two are a whole number of values, and for the
                // unsigned one that the first pointer is not before the second.
                .value = if (known == .ptr_offset_from)
                    llvm.LLVMBuildExactSDiv(b, llvm.LLVMBuildSub(b, to, from, ""), size, "")
                else
                    llvm.LLVMBuildExactUDiv(b, llvm.LLVMBuildNUWSub(b, to, from, ""), size, ""),
                .kind = kind,
            };
        },
        .copy => moved: {
            const operands = try site.operands(3);
            const element = try f.sized(try site.typeArg(0), "a copy of values");
            const src = try f.scalarOf(&operands[0], .pointer);
            const dst = try f.scalarOf(&operands[1], .pointer);
            const count = try f.scalarOf(&operands[2], .int);
            const size = existing(l, count.value, element.size);
            const alignment: c_uint = @intCast(element.@"align");
            // The two may overlap, which is what tells `copy` from `copy_nonoverlapping`.
            _ = llvm.LLVMBuildMemMove(b, dst.value, alignment, src.value, alignment, size);
            break :moved null;
        },
        .write_bytes => filled: {
            const operands = try site.operands(3);
            const element = try f.sized(try site.typeArg(0), "a fill of values");
            const dst = try f.scalarOf(&operands[0], .pointer);
            const byte = try f.scalarOf(&operands[1], .int);
            const count = try f.scalarOf(&operands[2], .int);
            const size = llvm.LLVMBuildMul(b, llvm.LLVMConstInt(llvm.LLVMTypeOf(count.value), element.size, 0), count.value, "");
            _ = llvm.LLVMBuildMemSet(b, dst.value, byte.value, size, @intCast(element.@"align"));
            break :filled null;
        },
        .volatile_copy_memory, .volatile_copy_nonoverlapping_memory => moved: {
            // The destination comes first, unlike `copy`.
            const operands = try site.operands(3);
            const element = try f.sized(try site.typeArg(0), "a volatile copy of values");
            const dst = try f.scalarOf(&operands[0], .pointer);
            const src = try f.scalarOf(&operands[1], .pointer);
            const count = try f.scalarOf(&operands[2], .int);
            const size = existing(l, count.value, element.size);
            const which = if (known == .volatile_copy_memory) "llvm.memmove" else "llvm.memcpy";
            const overloads = [_]llvm.LLVMTypeRef{ llvm.LLVMTypeOf(dst.value), llvm.LLVMTypeOf(src.value), llvm.LLVMTypeOf(size) };
            _ = l.callIntrinsic(which, &overloads, &.{ dst.value, src.value, size, volatileFlag(l) });
            break :moved null;
        },
        .volatile_set_memory => filled: {
            const operands = try site.operands(3);
            const element = try f.sized(try site.typeArg(0), "a volatile fill of values");
            const dst = try f.scalarOf(&operands[0], .pointer);
            const byte = try f.scalarOf(&operands[1], .int);
            const count = try f.scalarOf(&operands[2], .int);
            const size = existing(l, count.value, element.size);
            _ = l.callIntrinsic("llvm.memset", &.{ llvm.LLVMTypeOf(dst.value), llvm.LLVMTypeOf(size) }, &.{ dst.value, byte.value, size, volatileFlag(l) });
            break :filled null;
        },
        .compare_bytes => compared: {
            const operands = try site.operands(3);
            const left = try f.scalarOf(&operands[0], .pointer);
            const right = try f.scalarOf(&operands[1], .pointer);
            const count = try f.scalarOf(&operands[2], .int);
            const kind = try site.returns(destination, .int);
            const order = memcmp(l, left.value, right.value, count.value);
            // The intrinsic gives an `i32` whatever a C `int` is on the target.
            break :compared .{ .value = rvalue.resize(l, order, l.source.target.c_int_width, kind.primitive.int.bits, true), .kind = kind };
        },
        .raw_eq => equal: {
            const operands = try site.operands(2);
            const element = try f.sized(try site.typeArg(0), "a comparison of values");
            const left = try f.scalarOf(&operands[0], .pointer);
            const right = try f.scalarOf(&operands[1], .pointer);
            const kind = try site.returns(destination, .bool);
            const same = if (element.size == 0)
                llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), 1, 0)
            else if (element.size <= 2 * (l.source.target.pointer_width / 8)) small: {
                // Bytes that fit into two registers are compared as one integer.
                const ty = llvm.LLVMIntTypeInContext(l.context, @intCast(element.size * 8));
                const ours = llvm.LLVMBuildLoad2(b, ty, left.value, "");
                llvm.LLVMSetAlignment(ours, @intCast(element.@"align"));
                const theirs = llvm.LLVMBuildLoad2(b, ty, right.value, "");
                llvm.LLVMSetAlignment(theirs, @intCast(element.@"align"));
                break :small llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, ours, theirs, "");
            } else large: {
                const order = memcmp(l, left.value, right.value, llvm.LLVMConstInt(types.pointerSized(l), element.size, 0));
                break :large llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, order, llvm.LLVMConstInt(llvm.LLVMTypeOf(order), 0, 0), "");
            };
            break :equal .{ .value = same, .kind = kind };
        },
        .atomic_load => loaded: {
            const operands = try site.operands(1);
            const kind = try site.atomic(0);
            const from = try f.scalarOf(&operands[0], .pointer);
            const value = llvm.LLVMBuildLoad2(b, try types.scalar(l, kind, .memory), from.value, "");
            llvm.LLVMSetOrdering(value, try site.ordering(1));
            llvm.LLVMSetVolatile(value, @intFromBool(try site.constArg(2) != 0));
            // LLVM asks an atomic access to be aligned to its size, which is more than some types ask for.
            llvm.LLVMSetAlignment(value, types.bits(l, kind) / 8);
            break :loaded .{ .value = types.toImmediate(l, value, kind), .kind = kind };
        },
        .atomic_store => stored: {
            const operands = try site.operands(2);
            const kind = try site.atomic(0);
            const into = try f.scalarOf(&operands[0], .pointer);
            const value = try f.scalarOf(&operands[1], std.meta.activeTag(kind.primitive));
            const store = llvm.LLVMBuildStore(b, types.toMemory(l, value.value, kind), into.value);
            llvm.LLVMSetOrdering(store, try site.ordering(1));
            llvm.LLVMSetVolatile(store, @intFromBool(try site.constArg(2) != 0));
            llvm.LLVMSetAlignment(store, types.bits(l, kind) / 8);
            break :stored null;
        },
        .atomic_xchg, .atomic_xadd, .atomic_xsub, .atomic_and, .atomic_nand, .atomic_or, .atomic_xor, .atomic_max, .atomic_min, .atomic_umax, .atomic_umin => updated: {
            const operands = try site.operands(2);
            const kind = try site.atomic(0);
            const at = try f.scalarOf(&operands[0], .pointer);
            // The operand is a value of the type in memory. For the arithmetic on a pointer it is a `usize`, which
            // LLVM takes for one as it is.
            const operand = try f.scalarOf(&operands[1], null);
            if (operand.kind.primitive != .int and operand.kind.primitive != .pointer) {
                return l.malformed("`{s}` with a `{s}`", .{ name, @tagName(operand.kind.primitive) });
            }
            const op: llvm.LLVMAtomicRMWBinOp = switch (known) {
                .atomic_xchg => llvm.LLVMAtomicRMWBinOpXchg,
                .atomic_xadd => llvm.LLVMAtomicRMWBinOpAdd,
                .atomic_xsub => llvm.LLVMAtomicRMWBinOpSub,
                .atomic_and => llvm.LLVMAtomicRMWBinOpAnd,
                .atomic_nand => llvm.LLVMAtomicRMWBinOpNand,
                .atomic_or => llvm.LLVMAtomicRMWBinOpOr,
                .atomic_xor => llvm.LLVMAtomicRMWBinOpXor,
                .atomic_max => llvm.LLVMAtomicRMWBinOpMax,
                .atomic_min => llvm.LLVMAtomicRMWBinOpMin,
                .atomic_umax => llvm.LLVMAtomicRMWBinOpUMax,
                .atomic_umin => llvm.LLVMAtomicRMWBinOpUMin,
                else => unreachable,
            };
            // The ordering comes after the types: one for the exchange and the comparisons, two for the arithmetic,
            // whose operand has a type of its own.
            const ordering = try site.ordering(switch (known) {
                .atomic_xchg, .atomic_max, .atomic_min, .atomic_umax, .atomic_umin => 1,
                else => 2,
            });
            var before = llvm.LLVMBuildAtomicRMW(b, op, at.value, operand.value, ordering, 0);
            if (kind.primitive == .pointer and operand.kind.primitive != .pointer) {
                before = llvm.LLVMBuildIntToPtr(b, before, try types.scalar(l, kind, .immediate), "");
            }
            break :updated .{ .value = before, .kind = kind };
        },
        .atomic_cxchg, .atomic_cxchgweak => exchanged: {
            const operands = try site.operands(3);
            const kind = try site.atomic(0);
            const at = try f.scalarOf(&operands[0], .pointer);
            const expected = try f.scalarOf(&operands[1], std.meta.activeTag(kind.primitive));
            const new = try f.scalarOf(&operands[2], std.meta.activeTag(kind.primitive));
            const both = llvm.LLVMBuildAtomicCmpXchg(b, at.value, expected.value, new.value, try site.ordering(1), try site.ordering(2), 0);
            llvm.LLVMSetWeak(both, @intFromBool(known == .atomic_cxchgweak));
            // What was there, and whether it was what was expected: the tuple `(T, bool)`.
            const pair = switch (destination.layout.repr) {
                .scalar_pair => |pair| pair,
                else => return l.malformed("`{s}` gives something that is not a pair of scalars", .{name}),
            };
            try f.storePair(
                destination.address,
                pair,
                .{ .value = llvm.LLVMBuildExtractValue(b, both, 0, ""), .kind = kind },
                .{ .value = llvm.LLVMBuildExtractValue(b, both, 1, ""), .kind = types.boolean },
            );
            break :exchanged null;
        },
        .atomic_fence, .atomic_singlethreadfence => fenced: {
            _ = try site.operands(0);
            _ = llvm.LLVMBuildFence(b, try site.ordering(0), @intFromBool(known == .atomic_singlethreadfence), "");
            break :fenced null;
        },
    };

    if (result) |scalar| try f.write(destination, .{ .scalar = scalar });
    _ = if (call.target) |target| llvm.LLVMBuildBr(b, f.blocks[target.index()]) else llvm.LLVMBuildUnreachable(b);
}

/// A call of an LLVM intrinsic, declared in Rust as an `extern "unadjusted"` function with its LLVM name. Its
/// arguments and its result are passed as the LLVM values their layouts make them: a scalar as one, a SIMD value as
/// one vector. This is how rustc's LLVM backend calls them too.
pub fn lowerLlvm(f: *Function, call: *const Call, name: []const u8) codegen.Error!void {
    const l = f.l;
    const b = l.builder;
    const destination = try f.placeOf(&call.destination);
    var args: std.ArrayList(llvm.LLVMValueRef) = .empty;
    var params: std.ArrayList(llvm.LLVMTypeRef) = .empty;
    for (call.args) |*operand| {
        const value = switch (try f.read(operand)) {
            .nothing => continue,
            .scalar => |scalar| scalar.value,
            .memory => |place| switch (place.layout.repr) {
                .vector => vector: {
                    const ty = try types.vector(l, place.layout);
                    const loaded = llvm.LLVMBuildLoad2(b, ty, place.address.pointer, "");
                    llvm.LLVMSetAlignment(loaded, @intCast(place.address.alignment));
                    break :vector loaded;
                },
                else => return l.unsupported("passing `{f}` to the LLVM intrinsic `{s}`", .{ l.typeLabel(place.ty), name }),
            },
        };
        try args.append(l.arena, value);
        try params.append(l.arena, llvm.LLVMTypeOf(value));
    }
    const ret: llvm.LLVMTypeRef = if (destination.layout.size == 0) llvm.LLVMVoidTypeInContext(l.context) else switch (destination.layout.repr) {
        .scalar => |repr| try types.scalar(l, repr.scalar, .immediate),
        .vector => try types.vector(l, destination.layout),
        else => return l.unsupported("the LLVM intrinsic `{s}`, which gives `{f}`", .{ name, l.typeLabel(destination.ty) }),
    };
    const ty = llvm.LLVMFunctionType(ret, params.items.ptr, @intCast(params.items.len), 0);
    const name_z = try l.arena.dupeSentinel(u8, name, 0);
    const callee = llvm.LLVMGetNamedFunction(l.module, name_z) orelse llvm.LLVMAddFunction(l.module, name_z, ty);
    const result = llvm.LLVMBuildCall2(b, ty, callee, args.items.ptr, @intCast(args.items.len), "");
    if (destination.layout.size != 0) switch (destination.layout.repr) {
        .scalar => |repr| try f.write(destination, .{ .scalar = .{ .value = result, .kind = repr.scalar } }),
        else => {
            const stored = llvm.LLVMBuildStore(b, result, destination.address.pointer);
            llvm.LLVMSetAlignment(stored, @intCast(destination.address.alignment));
        },
    };
    _ = if (call.target) |target| llvm.LLVMBuildBr(b, f.blocks[target.index()]) else llvm.LLVMBuildUnreachable(b);
}

/// One call of an intrinsic, and what it is asked with.
const Site = struct {
    f: *Function,
    call: *const Call,
    intrinsic: *const Intrinsic,

    fn operands(site: Site, comptime count: usize) codegen.Error!*const [count]schema.Operand {
        const args = site.call.args;
        if (args.len != count) return site.f.l.malformed("`{s}` is passed {d} values", .{ site.intrinsic.name, args.len });
        return args[0..count];
    }

    fn genericArg(site: Site, index: usize) codegen.Error!*const schema.GenericArg {
        const args = site.intrinsic.generic_args;
        if (index >= args.len) return site.f.l.malformed("`{s}` with {d} generic arguments", .{ site.intrinsic.name, args.len });
        return &args[index];
    }

    /// The type the intrinsic is instantiated with for one of its parameters.
    fn typeArg(site: Site, index: usize) codegen.Error!schema.TypeId {
        return switch ((try site.genericArg(index)).*) {
            .type => |arg| arg.ty,
            else => site.f.l.malformed("generic argument {d} of `{s}` is not a type", .{ index, site.intrinsic.name }),
        };
    }

    /// The constant the intrinsic is instantiated with for one of its parameters: a `bool`, or an enum without fields.
    fn constArg(site: Site, index: usize) codegen.Error!u128 {
        const l = site.f.l;
        switch ((try site.genericArg(index)).*) {
            .@"const" => |*constant| if (function.bitsOf(l.source, constant)) |bits| return bits,
            else => {},
        }
        return l.malformed("generic argument {d} of `{s}` is not a constant written out", .{ index, site.intrinsic.name });
    }

    /// The ordering an atomic access is asked with, a `core::intrinsics::AtomicOrdering` by its discriminant.
    fn ordering(site: Site, index: usize) codegen.Error!llvm.LLVMAtomicOrdering {
        return switch (try site.constArg(index)) {
            0 => llvm.LLVMAtomicOrderingMonotonic,
            1 => llvm.LLVMAtomicOrderingRelease,
            2 => llvm.LLVMAtomicOrderingAcquire,
            3 => llvm.LLVMAtomicOrderingAcquireRelease,
            4 => llvm.LLVMAtomicOrderingSequentiallyConsistent,
            else => |other| site.f.l.malformed("`{s}` with the atomic ordering {d}", .{ site.intrinsic.name, other }),
        };
    }

    /// The scalar an atomic access reads or writes: an integer or a pointer, which is all rustc lets one be.
    fn atomic(site: Site, index: usize) codegen.Error!schema.Scalar {
        const l = site.f.l;
        const ty = try site.typeArg(index);
        switch ((try site.f.sized(ty, "an atomic access")).repr) {
            .scalar => |repr| switch (repr.scalar.primitive) {
                .int, .pointer => return repr.scalar,
                else => {},
            },
            else => {},
        }
        return l.malformed("`{s}` of `{f}`, which is neither an integer nor a pointer", .{ site.intrinsic.name, l.typeLabel(ty) });
    }

    /// The scalar the call gives back, which is what its destination holds.
    fn returns(site: Site, destination: function.Place, primitive: std.meta.Tag(schema.Primitive)) codegen.Error!schema.Scalar {
        switch (destination.layout.repr) {
            .scalar => |repr| if (repr.scalar.primitive == primitive) return repr.scalar,
            else => {},
        }
        return site.f.l.malformed("`{s}` gives something that is not a `{s}`", .{ site.intrinsic.name, @tagName(primitive) });
    }
};

/// The type of what `catch_unwind` tries: a function of the data it is handed.
fn tryFnType(l: *const Lowering) llvm.LLVMTypeRef {
    var params = [_]llvm.LLVMTypeRef{llvm.LLVMPointerTypeInContext(l.context, 0)};
    return llvm.LLVMFunctionType(llvm.LLVMVoidTypeInContext(l.context), &params, params.len, 0);
}

/// The function every `catch_unwind` of the module goes through, which says whether something was thrown. rustc
/// gives the landing pad that catches a function of its own in the same way: a pad that takes everything is then
/// in no function that has cleanup to do.
fn rustTry(l: *const Lowering) codegen.Error!llvm.LLVMValueRef {
    const name = "__rust_try";
    if (llvm.LLVMGetNamedFunction(l.module, name)) |known| return known;

    const b = l.builder;
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    const bit = llvm.LLVMInt1TypeInContext(l.context);
    var params = [_]llvm.LLVMTypeRef{ pointer, pointer, pointer };
    const trying = llvm.LLVMAddFunction(l.module, name, llvm.LLVMFunctionType(bit, &params, params.len, 0));
    llvm.LLVMSetLinkage(trying, llvm.LLVMInternalLinkage);
    attributes.ofGenerated(l, trying);
    const try_fn = llvm.LLVMGetParam(trying, 0);
    const data = llvm.LLVMGetParam(trying, 1);
    const catch_fn = llvm.LLVMGetParam(trying, 2);

    const current = llvm.LLVMGetInsertBlock(b);
    defer llvm.LLVMPositionBuilderAtEnd(b, current);
    // The function is nowhere in the source, whichever line needed it first.
    const located = llvm.LLVMGetCurrentDebugLocation2(b);
    defer llvm.LLVMSetCurrentDebugLocation2(b, located);
    llvm.LLVMSetCurrentDebugLocation2(b, null);
    const start = llvm.LLVMAppendBasicBlockInContext(l.context, trying, "start");
    const returned = llvm.LLVMAppendBasicBlockInContext(l.context, trying, "returned");
    const thrown = llvm.LLVMAppendBasicBlockInContext(l.context, trying, "thrown");

    llvm.LLVMPositionBuilderAtEnd(b, start);
    var tried = [_]llvm.LLVMValueRef{data};
    _ = llvm.LLVMBuildInvoke2(b, tryFnType(l), try_fn, &tried, tried.len, returned, thrown, "");

    llvm.LLVMPositionBuilderAtEnd(b, returned);
    _ = llvm.LLVMBuildRet(b, llvm.LLVMConstInt(bit, 0, 0));

    llvm.LLVMPositionBuilderAtEnd(b, thrown);
    const caught = try l.landingPad(trying, 1);
    // A null type is the clause that catches whatever is thrown.
    llvm.LLVMAddClause(caught, llvm.LLVMConstNull(pointer));
    var handed = [_]llvm.LLVMValueRef{ data, llvm.LLVMBuildExtractValue(b, caught, 0, "") };
    var catch_params = [_]llvm.LLVMTypeRef{ pointer, pointer };
    const catch_ty = llvm.LLVMFunctionType(llvm.LLVMVoidTypeInContext(l.context), &catch_params, catch_params.len, 0);
    _ = llvm.LLVMBuildCall2(b, catch_ty, catch_fn, &handed, handed.len, "");
    _ = llvm.LLVMBuildRet(b, llvm.LLVMConstInt(bit, 1, 0));
    return trying;
}

/// Calls the C function that compares bytes, which the target's C library has or the program brings with it.
fn memcmp(l: *const Lowering, left: llvm.LLVMValueRef, right: llvm.LLVMValueRef, count: llvm.LLVMValueRef) llvm.LLVMValueRef {
    const pointer = llvm.LLVMPointerTypeInContext(l.context, 0);
    var params = [_]llvm.LLVMTypeRef{ pointer, pointer, types.pointerSized(l) };
    const ty = llvm.LLVMFunctionType(llvm.LLVMIntTypeInContext(l.context, l.source.target.c_int_width), &params, params.len, 0);
    const callee = llvm.LLVMGetNamedFunction(l.module, "memcmp") orelse llvm.LLVMAddFunction(l.module, "memcmp", ty);
    var args = [_]llvm.LLVMValueRef{ left, right, count };
    return llvm.LLVMBuildCall2(l.builder, ty, callee, &args, args.len, "");
}

/// How many bytes `count` values of `size` bytes each take, for values that exist: no value takes more bytes than an
/// `isize` counts, so the product fits, as a signed number too.
fn existing(l: *const Lowering, count: llvm.LLVMValueRef, size: u64) llvm.LLVMValueRef {
    const bytes = llvm.LLVMBuildNUWMul(l.builder, count, llvm.LLVMConstInt(llvm.LLVMTypeOf(count), size, 0), "");
    // A product of two constants is one itself, which has no flags to set.
    if (llvm.LLVMIsAInstruction(bytes) != null) llvm.LLVMSetNSW(bytes, 1);
    return bytes;
}

/// The size and the alignment of a value, both as wide as a pointer. `carried` is what a wide pointer to the value
/// has besides its address, for a type whose values do not all have one size.
pub fn sizeAndAlign(f: *Function, ty: schema.TypeId, carried: ?Value) codegen.Error![2]llvm.LLVMValueRef {
    const l = f.l;
    const word = types.pointerSized(l);
    const layout = try f.laidOut(ty, "the size of a value");
    const name = l.typeLabel(ty);
    if (!function.unsized(layout)) {
        if (carried != null) return l.malformed("a wide pointer to `{f}`, which has a size", .{name});
        return .{ llvm.LLVMConstInt(word, layout.size, 0), llvm.LLVMConstInt(word, layout.@"align", 0) };
    }
    switch (l.typeOf(ty).kind) {
        .slice, .str => {
            const len = carried orelse return l.malformed("a thin pointer to `{f}`", .{name});
            if (len.kind.primitive != .int) return l.malformed("a pointer to `{f}` that does not carry a length", .{name});
            const stride = switch (layout.fields) {
                .array => |array| array.stride,
                else => return l.malformed("`{f}` is not laid out as an array", .{name}),
            };
            return .{ existing(l, len.value, stride), llvm.LLVMConstInt(word, layout.@"align", 0) };
        },
        // The vtable of the type behind a trait object says both, after its drop glue.
        .dynamic => {
            const vtable = carried orelse return l.malformed("a thin pointer to `{f}`", .{name});
            return .{ try f.vtableWord(vtable, 1), try f.vtableWord(vtable, 2) };
        },
        // A struct or a tuple that ends with such a value, as rustc computes it (`size_and_align_of_dst`): the
        // last field starts after the others, the value is aligned to the larger of the two alignments, and its size
        // is rounded up to that.
        .adt, .tuple => {
            const last, const pack = switch (l.typeOf(ty).kind) {
                .adt => |adt| struct_tail: {
                    if (adt.kind != .@"struct" or adt.variants.len != 1 or adt.variants[0].fields.len == 0) {
                        return l.malformed("`{f}` is unsized and no struct with a last field", .{name});
                    }
                    break :struct_tail .{ adt.variants[0].fields[adt.variants[0].fields.len - 1].ty, adt.pack };
                },
                .tuple => |tuple| tuple_tail: {
                    if (tuple.fields.len == 0) return l.malformed("`{f}` is unsized and has no fields", .{name});
                    break :tuple_tail .{ tuple.fields[tuple.fields.len - 1], null };
                },
                else => unreachable,
            };
            const offsets = switch (layout.fields) {
                .arbitrary => |fields| fields.offsets,
                else => return l.malformed("`{f}` is not laid out as a struct", .{name}),
            };
            if (offsets.len == 0) return l.malformed("`{f}` is laid out without fields", .{name});
            const tail_size, var tail_align = try sizeAndAlign(f, last, carried);
            if (pack) |packed_to| tail_align = l.callIntrinsic("llvm.umin", &.{word}, &.{ tail_align, llvm.LLVMConstInt(word, packed_to, 0) });
            const full_align = l.callIntrinsic("llvm.umax", &.{word}, &.{ llvm.LLVMConstInt(word, layout.@"align", 0), tail_align });
            const unrounded = llvm.LLVMBuildNUWAdd(l.builder, llvm.LLVMConstInt(word, offsets[offsets.len - 1], 0), tail_size, "");
            return .{ roundUp(l, unrounded, full_align), full_align };
        },
        // An `extern type`, whose size is for foreign code to know. rustc has the program panic.
        else => return l.unsupported("the size of a value of `{f}`", .{name}),
    }
}

/// `value` rounded up to a multiple of `alignment`, a power of two; both are as wide as a pointer.
pub fn roundUp(l: *const Lowering, value: llvm.LLVMValueRef, alignment: llvm.LLVMValueRef) llvm.LLVMValueRef {
    const b = l.builder;
    const word = types.pointerSized(l);
    const mask = llvm.LLVMBuildSub(b, alignment, llvm.LLVMConstInt(word, 1, 0), "");
    const raised = llvm.LLVMBuildAdd(b, value, mask, "");
    return llvm.LLVMBuildAnd(b, raised, llvm.LLVMBuildNeg(b, alignment, ""), "");
}

/// A volatile `memcpy` of `size` bytes, which is how rustc reads or writes a value that is not one scalar volatilely.
fn volatileCopy(l: *const Lowering, into: llvm.LLVMValueRef, from: llvm.LLVMValueRef, size: u64) void {
    if (size == 0) return;
    const word = types.pointerSized(l);
    _ = l.callIntrinsic("llvm.memcpy", &.{ llvm.LLVMTypeOf(into), llvm.LLVMTypeOf(from), word }, &.{ into, from, llvm.LLVMConstInt(word, size, 0), volatileFlag(l) });
}

/// The last argument of LLVM's memory intrinsics, when the access has to happen as written.
fn volatileFlag(l: *const Lowering) llvm.LLVMValueRef {
    return llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), 1, 0);
}
