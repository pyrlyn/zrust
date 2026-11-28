//! How an enum keeps which of its variants it is.
//!
//! rustc stores that in a tag: an integer that holds the discriminant, or, where one variant has a field that cannot
//! take every value, that field itself, with the values it cannot take standing for the other variants. Everything
//! here works on a tag that is already read or is yet to be written: where it lies is the business of `function.zig`.

const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const Lowering = @import("module.zig").Lowering;
const rvalue = @import("rvalue.zig");
const types = @import("types.zig");

const Value = rvalue.Value;

/// The discriminant a tag stands for, as an integer of the kind `to`.
pub fn discriminant(l: *const Lowering, encoding: schema.TagEncoding, stored: Value, to: schema.Scalar) codegen.Error!Value {
    const b = l.builder;
    const wanted = switch (to.primitive) {
        .int => |int| int.bits,
        else => return l.malformed("a discriminant that is not an integer", .{}),
    };
    const ty = try types.scalar(l, to, .immediate);
    const bits = try integer(l, stored);
    const value = switch (encoding) {
        .direct => rvalue.resize(l, bits.value, bits.width, wanted, bits.signed),
        .niche => |niche| decoded: {
            if (niche.last_niche_variant < niche.first_niche_variant) return l.malformed("a niche that stands for no variant", .{});
            const word = llvm.LLVMTypeOf(bits.value);
            // How far the tag is past the first value that stands for a variant. The subtraction wraps, so a value
            // before that one ends up above the last as well.
            const distance = llvm.LLVMBuildSub(b, bits.value, types.integer(word, niche.niche_start), "");
            const last = types.integer(word, niche.last_niche_variant - niche.first_niche_variant);
            const in_niche = llvm.LLVMBuildICmp(b, llvm.LLVMIntULE, distance, last, "");
            // rustc uses a niche only for an enum whose discriminants are the indices of its variants.
            const first = types.integer(ty, niche.first_niche_variant);
            const variant = llvm.LLVMBuildAdd(b, rvalue.resize(l, distance, bits.width, wanted, false), first, "");
            break :decoded llvm.LLVMBuildSelect(b, in_niche, variant, types.integer(ty, niche.untagged_variant), "");
        },
    };
    return .{ .value = value, .kind = to };
}

/// The tag to write for a variant with the discriminant `discr`. Null where nothing is written: the variant whose
/// field the niche is in is told by the values that field takes anyway.
pub fn tag(l: *const Lowering, encoding: schema.TagEncoding, kind: schema.Scalar, variant: u32, discr: u128) codegen.Error!?Value {
    const pattern: u128 = switch (encoding) {
        .direct => discr,
        .niche => |niche| stored: {
            if (variant == niche.untagged_variant) return null;
            if (variant < niche.first_niche_variant or variant > niche.last_niche_variant) {
                return l.malformed("variant {d} has no value in the niche", .{variant});
            }
            break :stored niche.niche_start +% (variant - niche.first_niche_variant);
        },
    };
    const ty = try types.scalar(l, kind, .immediate);
    const value = switch (kind.primitive) {
        .bool, .int => types.integer(ty, pattern),
        .pointer => llvm.LLVMConstIntToPtr(types.integer(llvm.LLVMIntTypeInContext(l.context, types.bits(l, kind)), pattern), ty),
        .float => return l.malformed("a tag that is a float", .{}),
    };
    return .{ .value = value, .kind = kind };
}

const Integer = struct { value: llvm.LLVMValueRef, width: u32, signed: bool };

/// A tag as the integer its encoding counts in: a `bool` is one bit in the form it is computed with, and a pointer
/// counts by its address.
fn integer(l: *const Lowering, stored: Value) codegen.Error!Integer {
    return switch (stored.kind.primitive) {
        .int => |int| .{ .value = stored.value, .width = int.bits, .signed = int.signed },
        .bool => .{ .value = stored.value, .width = 1, .signed = false },
        .pointer => address: {
            const width = types.bits(l, stored.kind);
            const word = llvm.LLVMIntTypeInContext(l.context, width);
            break :address .{ .value = llvm.LLVMBuildPtrToInt(l.builder, stored.value, word, ""), .width = width, .signed = false };
        },
        .float => l.malformed("a tag that is a float", .{}),
    };
}
