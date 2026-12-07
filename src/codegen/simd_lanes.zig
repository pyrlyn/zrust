//! The lanes of a SIMD value: which scalar they are and how many there are.
//!
//! rustc gives most SIMD types the layout of a vector, which says both. A `#[repr(simd, packed)]` type whose lane
//! count is no power of two, `core::simd::Simd<u8, 3>` for one, gets the layout of plain memory instead, because a
//! vector register would pad it. Its lanes are then read from the type, a struct whose one field is the array of
//! them, as rustc itself does in `Ty::simd_size_and_type`.
const std = @import("std");
const schema = @import("../zrmir/schema.zig");
const array_subslice = @import("array_subslice.zig");

pub const Lanes = struct { element: schema.Scalar, count: u64 };

/// The lanes of a value of type `id` with the layout `layout`, or null when it is no SIMD value.
///
/// The ZRMIR does not say that a struct is `#[repr(simd)]`. rustc lets nothing else be an operand or the result of a
/// `simd_*` intrinsic, so a caller that asks about one of those may take a struct of one array for a vector; what is
/// checked here is that the lanes are scalars and fill the value exactly, so that nothing is read or written past it.
pub fn of(types: []const schema.Type, layouts: []const schema.Layout, id: schema.TypeId, layout: *const schema.Layout) ?Lanes {
    switch (layout.repr) {
        .vector => |vector| return .{ .element = vector.element, .count = vector.count },
        .aggregate => |aggregate| if (!aggregate.sized) return null,
        .scalar, .scalar_pair => return null,
    }
    if (id.index() >= types.len) return null;
    const adt = switch (types[id.index()].kind) {
        .adt => |adt| adt,
        else => return null,
    };
    if (adt.kind != .@"struct" or adt.variants.len != 1 or adt.variants[0].fields.len != 1) return null;
    const field = adt.variants[0].fields[0].ty;
    if (field.index() >= types.len) return null;
    const array = switch (types[field.index()].kind) {
        .array => |array| array,
        else => return null,
    };
    const element = array_subslice.layoutOf(types, layouts, array.elem) catch return null;
    const scalar = switch (element.repr) {
        .scalar => |repr| repr.scalar,
        else => return null,
    };
    if (array.len == 0 or (std.math.mul(u64, element.size, array.len) catch return null) != layout.size) return null;
    return .{ .element = scalar, .count = array.len };
}

const t = std.testing;

fn typeId(index: u32) schema.TypeId {
    return @fromBackingInt(index);
}

fn layoutId(index: u32) schema.LayoutId {
    return @fromBackingInt(index);
}

fn memory(size: u64) schema.Layout {
    return .{ .size = size, .@"align" = 1, .uninhabited = false, .repr = .{ .aggregate = .{ .sized = true } }, .fields = .{ .arbitrary = .{ .offsets = &.{0} } }, .variants = .{ .single = .{ .index = 0 } } };
}

test "the lanes of a SIMD value: from a vector layout, from a packed struct of one array, and nothing else" {
    const byte: schema.Scalar = .{ .primitive = .{ .int = .{ .bits = 8, .signed = false } }, .valid_range = null };
    const word: schema.Scalar = .{ .primitive = .{ .int = .{ .bits = 32, .signed = true } }, .valid_range = null };
    var layouts = [_]schema.Layout{
        .{ .size = 1, .@"align" = 1, .uninhabited = false, .repr = .{ .scalar = .{ .scalar = byte } }, .fields = .primitive, .variants = .{ .single = .{ .index = 0 } } },
        memory(3),
        memory(3),
        .{ .size = 16, .@"align" = 16, .uninhabited = false, .repr = .{ .vector = .{ .element = word, .count = 4 } }, .fields = .{ .arbitrary = .{ .offsets = &.{0} } }, .variants = .{ .single = .{ .index = 0 } } },
        memory(6),
    };
    const one_array = [_]schema.Field{.{ .name = "0", .ty = typeId(1) }};
    const two_fields = [_]schema.Field{ .{ .name = "0", .ty = typeId(1) }, .{ .name = "1", .ty = typeId(0) } };
    const one_byte = [_]schema.Field{.{ .name = "0", .ty = typeId(0) }};
    const of_arrays = [_]schema.Field{.{ .name = "0", .ty = typeId(7) }};
    const types = [_]schema.Type{
        .{ .name = null, .layout = layoutId(0), .kind = .{ .uint = .{ .width = .u8 } } },
        .{ .name = null, .layout = layoutId(1), .kind = .{ .array = .{ .elem = typeId(0), .len = 3 } } },
        .{ .name = null, .layout = layoutId(2), .kind = .{ .adt = .{ .name = "Simd", .kind = .@"struct", .variants = &.{.{ .name = "Simd", .discr = 0, .fields = &one_array }}, .pack = 1 } } },
        .{ .name = null, .layout = layoutId(3), .kind = .{ .adt = .{ .name = "Simd", .kind = .@"struct", .variants = &.{.{ .name = "Simd", .discr = 0, .fields = &one_array }}, .pack = null } } },
        .{ .name = null, .layout = layoutId(2), .kind = .{ .adt = .{ .name = "Pair", .kind = .@"struct", .variants = &.{.{ .name = "Pair", .discr = 0, .fields = &two_fields }}, .pack = null } } },
        .{ .name = null, .layout = layoutId(2), .kind = .{ .adt = .{ .name = "Same", .kind = .@"union", .variants = &.{.{ .name = "Same", .discr = 0, .fields = &one_array }}, .pack = null } } },
        .{ .name = null, .layout = layoutId(2), .kind = .{ .adt = .{ .name = "Byte", .kind = .@"struct", .variants = &.{.{ .name = "Byte", .discr = 0, .fields = &one_byte }}, .pack = null } } },
        .{ .name = null, .layout = layoutId(4), .kind = .{ .array = .{ .elem = typeId(1), .len = 2 } } },
        .{ .name = null, .layout = layoutId(4), .kind = .{ .adt = .{ .name = "Rows", .kind = .@"struct", .variants = &.{.{ .name = "Rows", .discr = 0, .fields = &of_arrays }}, .pack = null } } },
    };

    // A layout that is a vector says it all, whatever the type.
    const whole = of(&types, &layouts, typeId(3), &layouts[3]).?;
    try t.expectEqual(@as(u64, 4), whole.count);
    try t.expectEqual(word, whole.element);

    const packed_lanes = of(&types, &layouts, typeId(2), &layouts[2]).?;
    try t.expectEqual(@as(u64, 3), packed_lanes.count);
    try t.expectEqual(byte, packed_lanes.element);

    // An array itself, a struct of two fields, a union, a struct of one scalar, an array of arrays.
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(1), &layouts[1]));
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(4), &layouts[2]));
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(5), &layouts[2]));
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(6), &layouts[2]));
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(8), &layouts[4]));
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(0), &layouts[0]));

    // Lanes that do not fill the value exactly are not taken for it: neither padded nor too many.
    layouts[2].size = 4;
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(2), &layouts[2]));
    layouts[2].size = 2;
    try t.expectEqual(@as(?Lanes, null), of(&types, &layouts, typeId(2), &layouts[2]));
}
