//! Checks what the JSON shape cannot express: that every id points into its table, and the few invariants the code
//! generator relies on without looking.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Diagnostic = @import("Diagnostic.zig");
const schema = @import("schema.zig");

pub fn validate(arena: Allocator, module: *const schema.Module, diagnostic: *Diagnostic) Diagnostic.Error!void {
    var validator: Validator = .{ .arena = arena, .module = module, .diagnostic = diagnostic };
    switch (module.target.pointer_width) {
        16, 32, 64 => {},
        else => |width| return validator.fail("a pointer width of {d} bits is not supported", .{width}),
    }
    switch (module.target.c_int_width) {
        16, 32, 64 => {},
        else => |width| return validator.fail("a C `int` of {d} bits is not supported", .{width}),
    }
    if (module.debug) |debug| switch (debug.dwarf_version) {
        2...5 => {},
        else => |dwarf| return validator.fail("DWARF version {d} is not supported", .{dwarf}),
    };
    try validator.walk(schema.Module, module);
}

const Validator = struct {
    arena: Allocator,
    module: *const schema.Module,
    diagnostic: *Diagnostic,
    /// The body block, local and scope ids are resolved against.
    body: ?*const schema.Body = null,
    path: [max_depth]Segment = undefined,
    depth: usize = 0,

    /// Deeper than the schema nests; the schema has no recursive types.
    const max_depth = 32;

    /// The largest alignment rustc gives a type.
    const max_align = 1 << 29;

    const Segment = union(enum) { field: []const u8, index: usize };

    fn fail(v: *Validator, comptime format: []const u8, args: anytype) Diagnostic.Error {
        var out: std.Io.Writer.Allocating = .init(v.arena);
        const writer = &out.writer;
        for (v.path[0..v.depth], 0..) |segment, i| {
            switch (segment) {
                .field => |name| writer.print("{s}{s}", .{ if (i == 0) "" else ".", name }) catch return error.OutOfMemory,
                .index => |index| writer.print("[{d}]", .{index}) catch return error.OutOfMemory,
            }
        }
        if (v.depth != 0) writer.writeAll(": ") catch return error.OutOfMemory;
        writer.print(format, args) catch return error.OutOfMemory;
        v.diagnostic.message = out.written();
        return error.Malformed;
    }

    fn push(v: *Validator, segment: Segment) void {
        v.path[v.depth] = segment;
        v.depth += 1;
    }

    fn pop(v: *Validator) void {
        v.depth -= 1;
    }

    fn walk(v: *Validator, comptime T: type, value: *const T) Diagnostic.Error!void {
        switch (T) {
            schema.Body => {
                if (value.blocks.len == 0) return v.fail("a body needs at least one block", .{});
                if (value.locals.len <= value.arg_count) {
                    return v.fail(
                        "{d} locals cannot hold the return place and {d} arguments",
                        .{ value.locals.len, value.arg_count },
                    );
                }
                const outer = v.body;
                v.body = value;
                defer v.body = outer;
                try v.walkParts(T, value);
                return v.scopes(value);
            },
            schema.File => if (value.hash) |hash| {
                const digits: usize = switch (hash.kind) {
                    .md5 => 32,
                    .sha1 => 40,
                    .sha256 => 64,
                };
                if (hash.value.len != digits) {
                    return v.fail("a `{s}` checksum of {d} characters", .{ @tagName(hash.kind), hash.value.len });
                }
                for (hash.value) |char| switch (char) {
                    '0'...'9', 'a'...'f' => {},
                    else => return v.fail("the checksum `{s}` is not written in hex", .{hash.value}),
                };
            },
            // A namespace comes after the one it is in, which is what lets a reader make them in one pass and what
            // keeps the chain from one to its root finite.
            schema.Namespace => if (value.parent) |parent| {
                if (parent.index() >= v.path[v.depth - 1].index) {
                    return v.fail("the parent {d} does not come before the namespace", .{parent.index()});
                }
            },
            schema.Memory => try v.memory(value),
            schema.Type => try v.simd(value),
            schema.Layout => try v.layout(value),
            schema.Primitive => switch (value.*) {
                .int => |int| switch (int.bits) {
                    8, 16, 32, 64, 128 => {},
                    else => |bits| return v.fail("an integer of {d} bits is not supported", .{bits}),
                },
                .bool, .float, .pointer => {},
            },
            schema.Const => try v.constant(value),
            schema.TypeKind => switch (value.*) {
                .adt => |adt| if (adt.pack) |pack| {
                    if (!std.math.isPowerOfTwo(pack) or pack > max_align) {
                        return v.fail("a type packed to {d} bytes, which is not a power of two up to {d}", .{ pack, max_align });
                    }
                },
                else => {},
            },
            schema.FnAttrs => if (value.alignment) |alignment| {
                if (!std.math.isPowerOfTwo(alignment) or alignment > max_align) {
                    return v.fail("a function aligned to {d} bytes, which is not a power of two up to {d}", .{ alignment, max_align });
                }
            },
            schema.Function => {
                try v.symbol(value.symbol, .@"fn");
                if (v.module.debug != null and value.subprogram == null) {
                    return v.fail("a module with debug info has a function without a subprogram", .{});
                }
            },
            schema.Static => try v.symbol(value.symbol, .static),
            schema.Entry => {
                try v.symbol(value.main, .@"fn");
                try v.symbol(value.start, .@"fn");
            },
            schema.GlobalAlloc => switch (value.*) {
                .function => |function| try v.symbol(function.symbol, .@"fn"),
                .static => |static| try v.symbol(static.symbol, .static),
                .vtable => |vtable| {
                    try v.reference(.allocs, vtable.alloc.index());
                    if (v.module.allocs[vtable.alloc.index()] != .memory) {
                        return v.fail("the vtable's alloc {d} is not memory", .{vtable.alloc.index()});
                    }
                },
                .memory, .type_id => {},
            },
            schema.Callee => switch (value.*) {
                .direct => |direct| try v.symbol(direct.symbol, .@"fn"),
                .intrinsic => |intrinsic| if (intrinsic.fallback) |fallback| try v.symbol(fallback, .@"fn"),
                .llvm_intrinsic => |intrinsic| if (!std.mem.startsWith(u8, intrinsic.name, "llvm.")) {
                    return v.fail("`{s}` is not the name of an LLVM intrinsic", .{intrinsic.name});
                },
                .virtual, .indirect => {},
            },
            schema.DropGlue => switch (value.*) {
                .direct => |direct| try v.symbol(direct.symbol, .@"fn"),
                .none, .virtual => {},
            },
            schema.UnsizeMetadata => switch (value.*) {
                .vtable => |vtable| {
                    try v.reference(.allocs, vtable.alloc.index());
                    if (v.module.allocs[vtable.alloc.index()] != .memory) {
                        return v.fail("the vtable's alloc {d} is not memory", .{vtable.alloc.index()});
                    }
                },
                .length, .upcast => {},
            },
            schema.TerminatorKind => switch (value.*) {
                .call => |call| if ((call.callee == .llvm_intrinsic) != (call.abi == null)) {
                    return v.fail("a call has an `abi` exactly when it does not call an LLVM intrinsic", .{});
                },
                .assert => |assertion| try v.symbol(assertion.panic, .@"fn"),
                .abort => |abort| try v.symbol(abort.panic, .@"fn"),
                else => {},
            },
            schema.UnwindAction => switch (value.*) {
                .terminate => |terminate| try v.symbol(terminate.panic, .@"fn"),
                .@"continue", .@"unreachable", .cleanup => {},
            },
            else => {},
        }
        try v.walkParts(T, value);
    }

    fn walkParts(v: *Validator, comptime T: type, value: *const T) Diagnostic.Error!void {
        switch (@typeInfo(T)) {
            .bool, .int => {},
            .@"enum" => if (@hasDecl(T, "refers_to")) try v.reference(T.refers_to, value.index()),
            .optional => |info| if (value.*) |*inner| try v.walk(info.child, inner),
            .pointer => |info| {
                comptime assert(info.size == .slice);
                if (info.child == u8) return;
                for (value.*, 0..) |*item, i| {
                    v.push(.{ .index = i });
                    defer v.pop();
                    try v.walk(info.child, item);
                }
            },
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
                v.push(.{ .field = name });
                defer v.pop();
                try v.walk(Field, &@field(value, name));
            },
            .@"union" => |info| inline for (info.field_names, info.field_types) |name, Payload| {
                if (value.* == @field(info.tag_type.?, name) and Payload != void) {
                    v.push(.{ .field = name });
                    defer v.pop();
                    try v.walk(Payload, &@field(value, name));
                }
            },
            else => @compileError("the validator cannot walk " ++ @typeName(T)),
        }
    }

    fn reference(v: *Validator, table: schema.Table, index: u32) Diagnostic.Error!void {
        const len = switch (table) {
            .files => v.module.files.len,
            .spans => v.module.spans.len,
            .types => v.module.types.len,
            .layouts => v.module.layouts.len,
            .fn_abis => v.module.fn_abis.len,
            .fn_attrs => v.module.fn_attrs.len,
            .allocs => v.module.allocs.len,
            .symbols => v.module.symbols.len,
            .namespaces => v.module.namespaces.len,
            .subprograms => v.module.subprograms.len,
            .blocks => (v.body orelse return v.fail("a block id outside of a body", .{})).blocks.len,
            .locals => (v.body orelse return v.fail("a local id outside of a body", .{})).locals.len,
            .scopes => (v.body orelse return v.fail("a scope id outside of a body", .{})).scopes.len,
        };
        if (index >= len) {
            return v.fail("id {d} is out of range: `{s}` has {d} entries", .{ index, @tagName(table), len });
        }
    }

    /// What debug info is built from without looking: a tree of scopes that starts at the function itself, and a
    /// scope for everything that becomes code.
    fn scopes(v: *Validator, body: *const schema.Body) Diagnostic.Error!void {
        for (body.scopes, 0..) |scope, index| {
            const parent = scope.parent orelse {
                if (index != 0) return v.fail("scope {d} has no parent and is not the first", .{index});
                if (scope.inlined != null) return v.fail("the scope of the function itself is inlined", .{});
                continue;
            };
            if (parent.index() >= index) return v.fail("scope {d} does not come after its parent {d}", .{ index, parent.index() });
        }
        if (v.module.debug == null) return;
        if (body.scopes.len == 0) return v.fail("a module with debug info has a body without scopes", .{});
        for (body.blocks, 0..) |block, index| {
            for (block.statements) |statement| {
                if (statement.scope == null) return v.fail("a statement of block {d} has no scope", .{index});
            }
            if (block.terminator.scope == null) return v.fail("the terminator of block {d} has no scope", .{index});
        }
    }

    fn symbol(v: *Validator, id: schema.SymbolId, kind: std.meta.Tag(schema.SymbolKind)) Diagnostic.Error!void {
        try v.reference(.symbols, id.index());
        const found = std.meta.activeTag(v.module.symbols[id.index()].kind);
        if (found != kind) {
            return v.fail("symbol {d} is a `{s}` where a `{s}` belongs", .{ id.index(), @tagName(found), @tagName(kind) });
        }
    }

    /// The lanes of a SIMD type are what an operation on it reads and writes, a lane at a time or all at once: they
    /// are scalars, as many as the layout says where it is a vector, and never more than the type has bytes for.
    fn simd(v: *Validator, value: *const schema.Type) Diagnostic.Error!void {
        const lanes = switch (value.kind) {
            .adt => |adt| adt.simd orelse return,
            else => return,
        };
        // The tables are walked in order, so neither id is checked by now.
        try v.reference(.types, lanes.element.index());
        const element_layout = v.module.types[lanes.element.index()].layout orelse return v.fail("a SIMD type with lanes of a type without a layout", .{});
        try v.reference(.layouts, element_layout.index());
        const element = &v.module.layouts[element_layout.index()];
        if (element.repr != .scalar) return v.fail("a SIMD type whose lanes are not scalars", .{});
        if (lanes.count == 0) return v.fail("a SIMD type without lanes", .{});
        const own = value.layout orelse return v.fail("a SIMD type without a layout", .{});
        try v.reference(.layouts, own.index());
        const whole = &v.module.layouts[own.index()];
        const bytes = std.math.mul(u64, lanes.count, element.size) catch return v.fail("a SIMD type of {d} lanes", .{lanes.count});
        if (bytes > whole.size) return v.fail("{d} lanes of {d} bytes in a SIMD type of {d} bytes", .{ lanes.count, element.size, whole.size });
        switch (whole.repr) {
            .vector => |vector| if (vector.count != lanes.count) {
                return v.fail("a SIMD type of {d} lanes with the layout of a vector of {d}", .{ lanes.count, vector.count });
            },
            else => {},
        }
    }

    fn layout(v: *Validator, value: *const schema.Layout) Diagnostic.Error!void {
        if (!std.math.isPowerOfTwo(value.@"align") or value.@"align" > max_align) {
            return v.fail("an alignment of {d} bytes is not a power of two up to {d}", .{ value.@"align", max_align });
        }
        const scalar = switch (value.repr) {
            .scalar => |repr| repr.scalar,
            .scalar_pair, .vector, .aggregate => return,
        };
        // The code generator reads and writes a scalar as an LLVM value of its kind, which must not reach past the
        // layout. An x87 float is padded to a size that depends on the target, so it is left alone.
        const size: u64 = switch (scalar.primitive) {
            .bool => 1,
            .int => |int| int.bits / 8,
            .float => |float| switch (float.format) {
                .f16, .f16b => 2,
                .f32 => 4,
                .f64 => 8,
                .f128, .ppc_f128 => 16,
                .x87_f80 => return,
            },
            .pointer => v.module.target.pointer_width / 8,
        };
        if (size != value.size) return v.fail("a scalar of {d} bytes in a layout of {d} bytes", .{ size, value.size });
    }

    /// The bytes of a constant are the whole value: the code generator reads them by the layout of the type.
    fn constant(v: *Validator, value: *const schema.Const) Diagnostic.Error!void {
        const bytes = switch (value.value) {
            .zero_sized => return,
            .memory => |memory_value| memory_value.bytes,
        };
        // The tables come before every constant in a module, so they are checked by now; the constant's own id is not.
        try v.reference(.types, value.ty.index());
        const id = v.module.types[value.ty.index()].layout orelse return;
        const size = v.module.layouts[id.index()].size;
        if (bytes.len / 2 != size) {
            return v.fail("a constant of {d} bytes for a type of {d} bytes", .{ bytes.len / 2, size });
        }
    }

    fn memory(v: *Validator, value: *const schema.Memory) Diagnostic.Error!void {
        if (value.bytes.len % 2 != 0) return v.fail("`bytes` has an odd number of characters", .{});
        var at: usize = 0;
        while (at < value.bytes.len) : (at += 2) {
            const pair = value.bytes[at..][0..2];
            if (std.mem.eql(u8, pair, "__")) continue;
            for (pair) |char| switch (char) {
                '0'...'9', 'a'...'f' => {},
                else => return v.fail("`bytes` has `{s}` at character {d}, which is neither a hex byte nor `__`", .{ pair, at }),
            };
        }

        const size = value.bytes.len / 2;
        const pointer_size = v.module.target.pointer_width / 8;
        for (value.relocs) |reloc| {
            if (reloc.offset > size or size - reloc.offset < pointer_size) {
                return v.fail("a pointer at offset {d} does not fit into {d} bytes", .{ reloc.offset, size });
            }
        }
    }
};
