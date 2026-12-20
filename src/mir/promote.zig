//! Only closed unary leaves with a checked C entry cross the native call boundary.
//! The runtime owns the mapping, including Darwin write protection and I-cache sync.
const std = @import("std");
const jit = @import("pyrlyn_jit");
const backend = @import("../codegen/zjit.zig");
const body = @import("../codegen/zjit/body.zig");
const zrmir = @import("../zrmir.zig");
const s = zrmir.schema;

pub const Native = struct {
    const Integer = *const fn (i32) callconv(.c) i32;
    const Predicate = *const fn (i64) callconv(.c) i64;

    id: usize,
    code: jit.JitRuntime.Function,
    entry: union(enum) { integer: Integer, predicate: Predicate },

    pub fn call(self: Native, x: i32) error{ InvalidChar, InvalidBool }!i32 {
        switch (self.entry) {
            .integer => |entry| return entry(x),
            .predicate => |entry| {
                if (!validChar(x)) return error.InvalidChar;
                // Read the entire register before narrowing so that a corrupt bool cannot look valid.
                return switch (entry(x)) {
                    0 => 0,
                    1 => 1,
                    else => error.InvalidBool,
                };
            },
        }
    }
};

pub fn validChar(x: i32) bool {
    return std.unicode.utf8ValidCodepoint(std.math.cast(u21, x) orelse return false);
}

fn unary(abi: *const s.FnAbi) bool {
    return !abi.c_variadic and !abi.can_unwind and abi.fixed_count == 1 and
        abi.args.len == 1;
}

fn predicateScalar(m: *const s.Module, arg: s.ArgAbi, comptime kind: enum { char, bool }) bool {
    const T = if (kind == .char) u32 else bool;
    const ty = m.types[arg.ty.index()];
    const layout = m.layouts[arg.layout.index()];
    if (arg.mode != .direct or ty.layout != arg.layout or layout.uninhabited or
        layout.size != @sizeOf(T) or layout.@"align" != @alignOf(T) or layout.repr != .scalar) return false;
    const scalar = layout.repr.scalar.scalar;
    const range = scalar.valid_range orelse return false;
    if (range.start != 0 or arg.mode.direct.attrs.ext == .sext) return false;
    const prim = scalar.primitive;
    return switch (kind) {
        .char => ty.kind == .char and prim == .int and !prim.int.signed and prim.int.bits == 32 and range.end == 0x10ffff,
        .bool => ty.kind == .bool and prim == .bool and range.end == 1,
    };
}

pub fn predicateSignature(m: *const s.Module, abi: *const s.FnAbi) bool {
    return abi.conv == .rust and unary(abi) and
        predicateScalar(m, abi.args[0], .char) and predicateScalar(m, abi.ret, .bool);
}

/// The interpreter also needs this contract for a root that calls a local predicate.
pub fn predicateAbi(m: *const s.Module, id: usize) bool {
    const item = &m.functions[id];
    const kind = m.symbols[item.symbol.index()].kind.@"fn";
    const abi = &m.fn_abis[kind.abi.index()];
    const locals = item.body.locals;
    return predicateSignature(m, abi) and item.body.arg_count == 1 and !item.track_caller and
        item.body.spread_arg == null and locals.len >= 2 and
        locals[1].ty == abi.args[0].ty and locals[0].ty == abi.ret.ty;
}

fn directI32(m: *const s.Module, arg: s.ArgAbi) bool {
    const kind = m.types[arg.ty.index()].kind;
    const layout = m.layouts[arg.layout.index()];
    if (kind != .int or kind.int.width != .i32 or arg.mode != .direct or
        layout.size != @sizeOf(i32) or layout.repr != .scalar) return false;
    const prim = layout.repr.scalar.scalar.primitive;
    return prim == .int and prim.int.signed and prim.int.bits == 32;
}

pub fn leaf(item: *const s.Function) bool {
    for (item.body.blocks) |block| if (block.terminator.kind == .call) return false;
    return true;
}

fn plainAttributes(attrs: s.FnAttrs) bool {
    return attrs.link_section == null and attrs.alignment == null and attrs.target_features.len == 0;
}

/// Whether `compile` could take this function as a unary C `i32` entry, short of lowering it. The interpreter makes a
/// single attempt, so it must not spend it on a function the signature already rules out.
pub fn eligible(m: *const s.Module, id: usize) bool {
    const item = &m.functions[id];
    const kind = m.symbols[item.symbol.index()].kind.@"fn";
    const abi = &m.fn_abis[kind.abi.index()];
    return abi.conv == .c and item.body.arg_count == 1 and unary(abi) and directI32(m, abi.args[0]) and directI32(m, abi.ret) and
        plainAttributes(m.fn_attrs[kind.attrs.index()]) and leaf(item);
}

pub fn compile(arena: std.mem.Allocator, m: *const s.Module, id: usize, diag: *zrmir.Diagnostic, predicate: bool) !Native {
    const item = &m.functions[id];
    const kind = m.symbols[item.symbol.index()].kind.@"fn";
    const attrs = m.fn_attrs[kind.attrs.index()];
    var abi = m.fn_abis[kind.abi.index()];
    if (predicate) {
        if (!predicateAbi(m, id)) return error.ExpectedCharPredicate;
        // Lower a fresh C entry from the same MIR. The Rust symbol is never called.
        // ZJIT carries both direct scalars in full integer registers on Apple ARM64.
        abi.conv = .c;
    } else if (abi.conv != .c or item.body.arg_count != 1 or !unary(&abi) or !directI32(m, abi.args[0]) or !directI32(m, abi.ret))
        return error.ExpectedUnaryCInt32;
    if (!plainAttributes(attrs)) return error.UnsupportedAttributes;
    if (!leaf(item)) return error.ExpectedLeaf;

    // body.lower uses the object module for target and symbol lookups only.
    var object = jit.object.Module.init(arena, .{ .arch = .aarch64, .format = .macho });
    var unit = try backend.initUnit(arena, m, diag, &object, null);
    var lowered = try body.lower(&unit, item, &abi);
    defer lowered.func.deinit();
    if (lowered.rejected) |err| return err;
    const f = &lowered.func;
    if (f.symbols.items.len != 0) return error.ExternalSymbols;
    try f.verify();
    if (predicate and (f.params != 1 or f.paramType(0) != .i64 or f.ret_ty != .i64 or
        f.ret2_ty != null or f.sret_param or f.hasArgAbi())) return error.UnexpectedPredicateEntry;
    var code = jit.CodeBuffer.init(arena);
    defer code.deinit();
    _ = try jit.aarch64_compiler.compile(arena, f, &code, .{});
    const mapping = try jit.JitRuntime.add(&code);
    return .{
        .id = id,
        .code = mapping,
        .entry = if (predicate)
            .{ .predicate = mapping.ptr(Native.Predicate) }
        else
            .{ .integer = mapping.ptr(Native.Integer) },
    };
}
