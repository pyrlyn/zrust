//! ZRMIR, the format `zrust_shim` hands a codegen unit over in. `docs/ZRMIR.md` is the specification.

const std = @import("std");

pub const Diagnostic = @import("zrmir/Diagnostic.zig");
pub const binary = @import("zrmir/binary.zig");
pub const codec = @import("zrmir/codec.zig");
pub const schema = @import("zrmir/schema.zig");
pub const validate = @import("zrmir/validate.zig").validate;

/// What a report calls a type: the name the module has for it or, where it has none (a build leaves them out), a
/// placeholder with the type's id, which the shim replaces with the name before anyone reads the report
/// (`docs/ZRMIR.md` §9, "Type names"). Nothing is printed until a report is, so a type that is never reported costs
/// nothing.
pub const TypeLabel = struct {
    name: ?[]const u8,
    id: schema.TypeId,

    /// What stands for the name of the type with the id it is formatted with. `shim/src/deferred_names.rs` looks for
    /// the same text.
    pub const placeholder = "<<zrust-type {d}>>";

    pub fn of(module: *const schema.Module, id: schema.TypeId) TypeLabel {
        return .{ .name = module.types[id.index()].name, .id = id };
    }

    pub fn format(label: TypeLabel, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (label.name) |name| return writer.writeAll(name);
        try writer.print(placeholder, .{label.id.index()});
    }
};

/// The lanes of a SIMD vector: what its layout says where that is a vector, and what its type says where it is not.
/// rustc lays a `#[repr(simd, packed)]` type whose lane count is no power of two out as an aggregate without padding
/// (`std::simd::Simd<u8, 3>` is three bytes), and its own code generators then take the lanes from the type. Null for
/// a type that is no SIMD vector.
pub fn simdLanes(module: *const schema.Module, ty: schema.TypeId, layout: *const schema.Layout) ?@FieldType(schema.ValueRepr, "vector") {
    switch (layout.repr) {
        .vector => |vector| return vector,
        else => {},
    }
    const lanes = switch (module.types[ty.index()].kind) {
        .adt => |adt| adt.simd orelse return null,
        else => return null,
    };
    const element = module.layouts[(module.types[lanes.element.index()].layout orelse return null).index()];
    return switch (element.repr) {
        .scalar => |repr| .{ .element = repr.scalar, .count = lanes.count },
        else => null,
    };
}

/// The mangled symbol of a subprogram, which the module holds once where the subprogram is a symbol of it.
pub fn linkageName(module: *const schema.Module, subprogram: *const schema.Subprogram) []const u8 {
    return switch (subprogram.linkage_name) {
        .symbol => |symbol| module.symbols[symbol.id.index()].name,
        .text => |text| text.name,
    };
}

/// What compiling a module needs of its file: it decodes strictly and its references hold. `input` must outlive the
/// module.
pub fn load(arena: std.mem.Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    // A build hands the module over in the binary form; a dump (`ZRUST_ZRMIR_ONLY`, `ZRUST_KEEP_ZRMIR`) is JSON.
    const module = if (binary.isBinary(input)) try binary.decode(arena, input, diagnostic) else try codec.decode(arena, input, diagnostic);
    try validate(arena, &module, diagnostic);
    return module;
}

/// Everything `zrust-codegen --check` promises about a file: what `load` does, and that the file is in canonical
/// form. Writing the module again to compare it costs a build time and proves nothing new about a file the shim wrote
/// a moment ago, so only a check does it; the tests check every file they dump. `input` must outlive the module.
pub fn check(arena: std.mem.Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    const module = try load(arena, input, diagnostic);
    if (binary.isBinary(input)) {
        // The binary form has one way to write a module too.
        const output = try binary.encode(arena, &module);
        if (std.mem.findDiff(u8, input, output)) |offset| {
            return diagnostic.fail(arena, "byte {d}: the binary module is not canonical", .{offset});
        }
        return module;
    }
    try codec.checkCanonical(arena, &module, input, diagnostic);
    return module;
}

test {
    _ = @import("zrmir/tests.zig");
}
