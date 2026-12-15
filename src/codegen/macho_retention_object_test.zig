//! Verify the metadata edit against actual ZJIT-produced objects, not just synthetic nlist fixtures.
const std = @import("std");
const object = @import("pyrlyn_jit").object;
const symbols = @import("macho_symbols.zig");

test "generated Mach-O defined local/global/weak statics get exact retention flags" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var module: object.Module = .init(arena, .{ .format = .macho, .arch = .aarch64 });
    defer module.deinit();
    const local = try module.symbol("local_keep");
    const global = try module.symbol("global_keep");
    const weak = try module.symbol("weak_keep");
    const ordinary = try module.symbol("ordinary");
    try module.addData(local, .local, .rodata, &.{1}, 1, &.{});
    try module.addData(global, .global, .data, &.{2}, 1, &.{});
    try module.addData(weak, .weak, .rodata, &.{3}, 1, &.{});
    try module.addData(ordinary, .global, .rodata, &.{4}, 1, &.{});
    module.hide(weak);
    const bytes = try module.write(arena);
    const before = try arena.dupe(u8, bytes);
    try symbols.retainDefined(arena, bytes, &.{ "local_keep", "global_keep", "weak_keep" });
    const table = (try symbols.parse(bytes)).?;
    var found: usize = 0;
    for (0..table.nsyms) |i| {
        const name = try table.name(i);
        const at = table.symoff + i * symbols.symbol_size + @offsetOf(std.macho.nlist_64, "n_desc");
        const old = std.mem.readInt(u16, before[at..][0..2], .little);
        const new = std.mem.readInt(u16, bytes[at..][0..2], .little);
        const retain = std.mem.eql(u8, name, "_local_keep") or std.mem.eql(u8, name, "_global_keep") or std.mem.eql(u8, name, "_weak_keep");
        try std.testing.expectEqual(old | if (retain) @as(u16, std.macho.N_NO_DEAD_STRIP) else 0, new);
        if (retain) {
            found += 1;
            std.mem.writeInt(u16, before[at..][0..2], new, .little);
        }
    }
    try std.testing.expectEqual(@as(usize, 3), found);
    try std.testing.expectEqualSlices(u8, before, bytes);
}
