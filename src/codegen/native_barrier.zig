//! Narrow native AArch64 instruction synchronization barrier. ZJIT v0.4 has the ISA
//! encoding but no side-effecting ISB IR operation. Emit a local leaf in the same
//! object and use an opaque call (never replace ISB with a memory fence or no-op).
const std = @import("std");
const pj = @import("pyrlyn_jit");
const object = pj.object;

pub const symbol_name = "__zrust_internal_isb_sy";

// Independent llvm-mc -triple=aarch64 --show-encoding: ISB SY; RET.
// No stack, register writes (other than ordinary return control flow), or calls.
const leaf = [_]u8{ 0xdf, 0x3f, 0x03, 0xd5, 0xc0, 0x03, 0x5f, 0xd6 };

/// Caller validates the literal i32 and target before requesting a leaf. This
/// helper has no runtime argument: all other immediates remain unsupported.
pub fn supportsImmediate(bits: u32, memory_hex: []const u8, relocations: usize) bool {
    return bits == 32 and relocations == 0 and std.ascii.eqlIgnoreCase(memory_hex, "0f000000");
}

/// Define a local leaf. Caller ensures the synthetic name cannot coincide with a
/// source symbol and invokes this once per CGU.
pub fn define(module: *object.Module) object.Error!u32 {
    if (module.target.arch != .aarch64) return error.UnsupportedRelocation;
    const sym = try module.symbol(symbol_name);
    try module.addCode(sym, .local, &leaf, &.{}, &.{});
    // Frameless leaf: no SP or LR save/restore and no landing pads.
    try module.addUnwind(sym, leaf.len, &.{}, null);
    return sym;
}

test "only the literal 32-bit SY ISB immediate is selected" {
    try std.testing.expect(supportsImmediate(32, "0f000000", 0));
    try std.testing.expect(supportsImmediate(32, "0F000000", 0));
    try std.testing.expect(!supportsImmediate(32, "0e000000", 0));
    try std.testing.expect(!supportsImmediate(32, "0000000f", 0));
    try std.testing.expect(!supportsImmediate(32, "0f______", 0));
    try std.testing.expect(!supportsImmediate(32, "0f0000", 0));
    try std.testing.expect(!supportsImmediate(32, "0f000000", 1));
    try std.testing.expect(!supportsImmediate(64, "0f00000000000000", 0));
}

test "local ISB helper and real called relocation survive object emission in Mach-O and ELF" {
    // An ignored call result must not erase the barrier. Generate the caller through ZJIT IR,
    // not by hand-constructing an instruction that the optimizer never sees.
    for ([_]object.Format{ .macho, .elf }) |format| {
        var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer state.deinit();
        const arena = state.allocator();
        var module: object.Module = .init(arena, .{ .format = format, .arch = .aarch64 });
        defer module.deinit();
        const helper = try define(&module);
        try std.testing.expectEqual(object.Binding.local, module.symbols.items[helper].binding);
        try std.testing.expectEqual(@as(u64, leaf.len), module.symbols.items[helper].size);
        var caller = try pj.ir.parse(arena,
            "func caller 0\nentry:\n  v0 = call @" ++ symbol_name ++ "\n  v1 = const 0\n  ret v1\n");
        defer caller.deinit();
        try module.addFunc(arena, &caller, try module.symbol("caller"), .global);
        var calls: usize = 0;
        for (module.relocs[@intFromEnum(object.SectionKind.text)].items) |reloc| {
            if (reloc.kind == .a64_call26 and reloc.sym == helper) calls += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), calls);
        const bytes = try module.write(arena);
        try std.testing.expect(std.mem.find(u8, bytes, &leaf) != null);
        try std.testing.expect(std.mem.find(u8, bytes, symbol_name) != null);
        try std.testing.expect(std.mem.find(u8, bytes, if (format == .macho) "__compact_unwind" else ".eh_frame") != null);
        if (format == .macho) {
            const unwind = module.bytes[@intFromEnum(object.SectionKind.compact_unwind)].items;
            try std.testing.expectEqual(@as(u32, 8), std.mem.readInt(u32, unwind[8..12], .little));
            try std.testing.expectEqual(@as(u32, 0x02000000), std.mem.readInt(u32, unwind[12..16], .little));
        }
    }
}
