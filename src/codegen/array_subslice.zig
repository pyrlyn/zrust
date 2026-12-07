//! Resolve a fixed-array MIR subslice using the exact interned result type.
//! The projection itself does not name that type; do not invent a layout.
const std = @import("std");
const schema = @import("../zrmir/schema.zig");

pub const Resolved = struct { ty: schema.TypeId, layout: *const schema.Layout, offset: u64 };
pub const Error = error{ Malformed, Unsupported };

/// The layout of a type, with both indices checked: the ZRMIR is read as it came.
pub fn layoutOf(types: []const schema.Type, layouts: []const schema.Layout, id: schema.TypeId) Error!*const schema.Layout {
    if (id.index() >= types.len) return error.Malformed;
    const li = types[id.index()].layout orelse return error.Malformed;
    if (li.index() >= layouts.len) return error.Malformed;
    return &layouts[li.index()];
}

fn arrayShape(layout: *const schema.Layout, len: u64) Error!u64 {
    const shape = switch (layout.fields) {
        .array => |a| a,
        else => return error.Malformed,
    };
    if (layout.repr == .aggregate and !layout.repr.aggregate.sized) return error.Malformed;
    if (shape.count != len or (std.math.mul(u64, shape.stride, len) catch return error.Malformed) != layout.size) return error.Malformed;
    return shape.stride;
}

/// Only absolute fixed-array ends are handled here. Slices (dynamically carried
/// lengths) and unsupported encodings keep their distinct existing paths.
pub fn resolve(types: []const schema.Type, layouts: []const schema.Layout, source: schema.TypeId, from: u64, to: u64, from_end: bool) Error!Resolved {
    if (from_end) return error.Unsupported;
    const parent = try layoutOf(types, layouts, source);
    const a = switch (types[source.index()].kind) {
        .array => |a| a,
        else => return error.Malformed,
    };
    if (from > to or to > a.len) return error.Malformed;
    const stride = try arrayShape(parent, a.len);
    const element = try layoutOf(types, layouts, a.elem);
    if (stride < element.size or element.@"align" == 0 or parent.@"align" != element.@"align" or stride % element.@"align" != 0) return error.Malformed;
    const count = to - from;
    const offset = std.math.mul(u64, from, stride) catch return error.Malformed;
    const size = std.math.mul(u64, count, stride) catch return error.Malformed;
    if (offset > parent.size or size > parent.size - offset) return error.Malformed;
    var result: ?Resolved = null;
    for (types, 0..) |ty, i| {
        if (ty.kind != .array or ty.kind.array.elem != a.elem or ty.kind.array.len != count) continue;
        const id: schema.TypeId = @fromBackingInt(@intCast(i));
        if (result != null) return error.Unsupported;
        const layout = try layoutOf(types, layouts, id);
        if (layout.size != size or layout.@"align" != parent.@"align" or try arrayShape(layout, count) != stride) return error.Malformed;
        result = .{ .ty = id, .layout = layout, .offset = offset };
    }
    return result orelse error.Unsupported;
}

const t = std.testing;
fn arrayLayout(n: u64, stride: u64, alignment: u64) schema.Layout {
    return .{ .size = n * stride, .@"align" = alignment, .uninhabited = false, .repr = .{ .aggregate = .{ .sized = true } }, .fields = .{ .array = .{ .stride = stride, .count = n } }, .variants = .{ .single = .{ .index = 0 } } };
}

test "fixed array subslice: interned exact length, layout, bounds, zero length and refusal" {
    var layouts = [_]schema.Layout{ arrayLayout(4, 16, 8), arrayLayout(2, 16, 8), arrayLayout(0, 16, 8), .{ .size = 16, .@"align" = 8, .uninhabited = false, .repr = .{ .aggregate = .{ .sized = true } }, .fields = .{ .arbitrary = .{ .offsets = &.{ 0, 8 } } }, .variants = .{ .single = .{ .index = 0 } } } };
    const types = [_]schema.Type{
        .{ .name = null, .layout = @fromBackingInt(@intCast(0)), .kind = .{ .array = .{ .elem = @fromBackingInt(@intCast(3)), .len = 4 } } },
        .{ .name = null, .layout = @fromBackingInt(@intCast(1)), .kind = .{ .array = .{ .elem = @fromBackingInt(@intCast(3)), .len = 2 } } },
        .{ .name = null, .layout = @fromBackingInt(@intCast(2)), .kind = .{ .array = .{ .elem = @fromBackingInt(@intCast(3)), .len = 0 } } },
        .{ .name = null, .layout = @fromBackingInt(@intCast(3)), .kind = .{ .tuple = .{ .fields = &.{} } } },
    };
    const mid = try resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 3, false);
    try t.expectEqual(@as(schema.TypeId, @fromBackingInt(@intCast(1))), mid.ty);
    try t.expectEqual(@as(u64, 16), mid.offset);
    try t.expectEqual(@as(u64, 32), mid.layout.size);
    const empty = try resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 4, 4, false);
    try t.expectEqual(@as(u64, 64), empty.offset);
    try t.expectEqual(@as(u64, 0), empty.layout.size);
    try t.expectError(error.Malformed, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 3, 2, false));
    try t.expectError(error.Malformed, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 5, false));
    try t.expectError(error.Unsupported, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 0, 1, false));
    try t.expectError(error.Unsupported, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 1, true));
    const duplicate = types ++ .{types[1]};
    try t.expectError(error.Unsupported, resolve(&duplicate, &layouts, @fromBackingInt(@intCast(0)), 1, 3, false));
    layouts[1].size = 31;
    try t.expectError(error.Malformed, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 3, false));
}

test "fixed array subslice: zero-size elements and layout overflow" {
    var layouts = [_]schema.Layout{ arrayLayout(4, 0, 1), arrayLayout(2, 0, 1), .{ .size = 0, .@"align" = 1, .uninhabited = false, .repr = .{ .aggregate = .{ .sized = true } }, .fields = .primitive, .variants = .{ .single = .{ .index = 0 } } } };
    const types = [_]schema.Type{
        .{ .name = null, .layout = @fromBackingInt(@intCast(0)), .kind = .{ .array = .{ .elem = @fromBackingInt(@intCast(2)), .len = 4 } } },
        .{ .name = null, .layout = @fromBackingInt(@intCast(1)), .kind = .{ .array = .{ .elem = @fromBackingInt(@intCast(2)), .len = 2 } } },
        .{ .name = null, .layout = @fromBackingInt(@intCast(2)), .kind = .{ .tuple = .{ .fields = &.{} } } },
    };
    const sub = try resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 3, false);
    try t.expectEqual(@as(u64, 0), sub.offset);
    try t.expectEqual(@as(u64, 0), sub.layout.size);
    layouts[0].fields.array.stride = std.math.maxInt(u64);
    try t.expectError(error.Malformed, resolve(&types, &layouts, @fromBackingInt(@intCast(0)), 1, 3, false));
}
