//! Only a closed, unary C leaf may cross the interpreter's native call boundary.
//! The runtime owns the mapping, including Darwin write protection and I-cache sync.
const std = @import("std");
const jit = @import("pyrlyn_jit");
const backend = @import("../codegen/zjit.zig");
const body = @import("../codegen/zjit/body.zig");
const zrmir = @import("../zrmir.zig");
const s = zrmir.schema;

pub const Native = struct {
    id: usize,
    code: jit.JitRuntime.Function,

    pub fn call(self: Native, x: i32) i32 {
        const entry = self.code.ptr(*const fn (i32) callconv(.c) i32);
        return entry(x);
    }
};

fn directI32(m: *const s.Module, arg: s.ArgAbi) bool {
    const kind = m.types[arg.ty.index()].kind;
    const layout = m.layouts[arg.layout.index()];
    if (kind != .int or kind.int.width != .i32 or arg.mode != .direct or
        layout.size != @sizeOf(i32) or layout.repr != .scalar) return false;
    const prim = layout.repr.scalar.scalar.primitive;
    return prim == .int and prim.int.signed and prim.int.bits == 32;
}

/// Whether `compile` could take this function, short of lowering it. The interpreter makes a single attempt, so it
/// must not spend it on a function the signature already rules out.
pub fn eligible(m: *const s.Module, id: usize) bool {
    check(m, id) catch return false;
    return true;
}

fn check(m: *const s.Module, id: usize) error{ ExpectedUnaryCInt32, UnsupportedAttributes, ExpectedLeaf }!void {
    const item = &m.functions[id];
    const kind = m.symbols[item.symbol.index()].kind.@"fn";
    const attrs = m.fn_attrs[kind.attrs.index()];
    const abi = &m.fn_abis[kind.abi.index()];
    if (abi.conv != .c or abi.c_variadic or abi.can_unwind or abi.fixed_count != 1 or abi.args.len != 1 or
        item.body.arg_count != 1 or !directI32(m, abi.args[0]) or !directI32(m, abi.ret))
        return error.ExpectedUnaryCInt32;
    if (attrs.link_section != null or attrs.alignment != null or attrs.target_features.len != 0)
        return error.UnsupportedAttributes;
    for (item.body.blocks) |block| if (block.terminator.kind == .call) return error.ExpectedLeaf;
}

pub fn compile(arena: std.mem.Allocator, m: *const s.Module, id: usize, diag: *zrmir.Diagnostic) !Native {
    try check(m, id);
    const item = &m.functions[id];
    const kind = m.symbols[item.symbol.index()].kind.@"fn";
    const abi = &m.fn_abis[kind.abi.index()];

    // body.lower uses the object module for target and symbol lookups only.
    var object = jit.object.Module.init(arena, .{ .arch = .aarch64, .format = .macho });
    var unit = try backend.initUnit(arena, m, diag, &object, null);
    var lowered = try body.lower(&unit, item, abi);
    defer lowered.func.deinit();
    if (lowered.rejected) |err| return err;
    if (lowered.func.symbols.items.len != 0) return error.ExternalSymbols;
    try lowered.func.verify();
    var code = jit.CodeBuffer.init(arena);
    defer code.deinit();
    _ = try jit.aarch64_compiler.compile(arena, &lowered.func, &code, .{});
    return .{ .id = id, .code = try jit.JitRuntime.add(&code) };
}
