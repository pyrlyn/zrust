//! Native atomic leaf helper object emission, initially only Apple AArch64. The existing helper ABI and
//! hidden, weak symbol names are unchanged. Every other target or helper set takes the existing LLVM path.
const std = @import("std");
const pj = @import("pyrlyn_jit");
const atomics = @import("atomics.zig");
const a64 = @import("atomics_a64.zig");
const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");

const object = pj.object;

fn supportedTarget(target: *const zrmir.schema.Target) bool {
    return target.pointer_width == 64 and target.endian == .little and target.is_like_darwin and
        (std.mem.eql(u8, target.triple, "aarch64-apple-darwin") or std.mem.eql(u8, target.triple, "arm64-apple-darwin"));
}

fn objectError(arena: std.mem.Allocator, diagnostic: *zrmir.Diagnostic, err: object.Error) codegen.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => codegen.fail(diagnostic, arena, "cannot emit native atomic helper object: {s}", .{@errorName(err)}),
    };
}

/// Null means the complete set must be written by LLVM instead. Errors after opting into the native path
/// are reported, not concealed by a provider fallback.
fn objectBytes(
    arena: std.mem.Allocator,
    target: *const zrmir.schema.Target,
    used: *const atomics.Used,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!?[]u8 {
    if (!supportedTarget(target) or !a64.supports(used)) return null;
    var module: object.Module = .init(arena, .{ .arch = .aarch64, .format = .macho });
    defer module.deinit();
    for (used, 0..) |word, w| {
        var bits = word;
        while (bits != 0) : (bits &= bits - 1) {
            const helper = atomics.Helper.fromIndex(w * atomics.word_bits + @ctz(bits));
            const code = a64.encode(helper).?;
            var name: [atomics.name_max]u8 = undefined;
            const sym = module.symbol(helper.name(&name)) catch |err| return objectError(arena, diagnostic, err);
            var buffer: [a64.max_words * @sizeOf(u32)]u8 = undefined;
            for (code.words[0..code.len], 0..) |instruction, i| {
                std.mem.writeInt(u32, buffer[i * 4 ..][0..4], instruction, .little);
            }
            const bytes = buffer[0 .. code.len * 4];
            module.addCode(sym, .weak, bytes, &.{}, &.{}) catch |err| return objectError(arena, diagnostic, err);
            module.hide(sym);
            // A leaf never adjusts SP or LR, has no calls and no landing pads. Preserve a valid compact unwind entry.
            module.addUnwind(sym, @intCast(bytes.len), &.{}, null) catch |err| return objectError(arena, diagnostic, err);
        }
    }
    return module.write(arena) catch |err| return objectError(arena, diagnostic, err);
}

/// True if the native object was written; false retains the LLVM fallback for the entire set.
pub fn write(
    arena: std.mem.Allocator,
    io: std.Io,
    target: *const zrmir.schema.Target,
    used: *const atomics.Used,
    path: []const u8,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!bool {
    const bytes = try objectBytes(arena, target, used, diagnostic) orelse return false;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch |err| {
        return codegen.fail(diagnostic, arena, "cannot write {s}: {s}", .{ path, @errorName(err) });
    };
    return true;
}

fn fixtureTarget() zrmir.schema.Target {
    return .{
        .triple = "aarch64-apple-darwin", .llvm_target = "arm64-apple-macosx11.0.0", .data_layout = "",
        .cpu = "generic", .features = "", .relocation_model = .pic, .tls_model = .general_dynamic,
        .pointer_width = 64, .c_int_width = 32, .endian = .little, .is_like_darwin = true,
    };
}

test "native object emits Mach-O helper names and leaf unwind; unsupported sets do not emit" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var diagnostic: zrmir.Diagnostic = .{};
    var used: atomics.Used = @splat(0);
    var target = fixtureTarget();
    atomics.mark(&used, .{ .op = .load, .bits = 64, .ordering = .acquire });
    atomics.mark(&used, .{ .op = .store, .bits = 16, .ordering = .release });
    atomics.mark(&used, .{ .op = .fence, .ordering = .seq_cst });
    atomics.mark(&used, .{ .op = .xadd, .bits = 64, .ordering = .acq_rel });
    atomics.mark(&used, .{ .op = .cxchgweak, .bits = 8, .ordering = .relaxed, .failure = .seq_cst });
    atomics.mark(&used, .{ .op = .nand, .bits = 16, .ordering = .seq_cst });
    const bytes = (try objectBytes(arena, &target, &used, &diagnostic)).?;
    const inspected = (try @import("atomic_symbols_macho.zig").inspect(bytes)).?;
    try std.testing.expectEqual(@as(usize, 6), inspected.count);
    try std.testing.expectEqual(used, inspected.used);
    try std.testing.expectEqualSlices(u8, &.{ 0xcf, 0xfa, 0xed, 0xfe }, bytes[0..4]);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_load_64_acquire") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_store_16_release") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_fence_seq_cst") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "__compact_unwind") != null);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_xadd_64_acq_rel") != null);
    // Six instructions must be retained, not truncated to the original two-word leaf buffer.
    try std.testing.expect(std.mem.find(u8, bytes, &.{ 0x02, 0xfc, 0x5f, 0xc8, 0x43, 0x00, 0x01, 0x8b, 0x03, 0xfc, 0x04, 0xc8, 0xa4, 0xff, 0xff, 0x35, 0xe0, 0x03, 0x02, 0xaa, 0xc0, 0x03, 0x5f, 0xd6 }) != null);
    try std.testing.expect(std.mem.find(u8, bytes, &.{ 0x00, 0xfc, 0xdf, 0xc8, 0xc0, 0x03, 0x5f, 0xd6 }) != null);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_cxchgweak_8_relaxed_seq_cst") != null);
    // Nine words, including mismatch CLREX and old-value return; no truncation in the object.
    try std.testing.expect(std.mem.find(u8, bytes, &.{ 0x03, 0xfc, 0x5f, 0x08, 0x7f, 0x00, 0x21, 0x6b, 0x81, 0x00, 0x00, 0x54, 0x02, 0xfc, 0x04, 0x08, 0x84, 0xff, 0xff, 0x35, 0x02, 0x00, 0x00, 0x14, 0x5f, 0x3f, 0x03, 0xd5, 0xe0, 0x03, 0x03, 0xaa, 0xc0, 0x03, 0x5f, 0xd6 }) != null);
    try std.testing.expect(std.mem.find(u8, bytes, "___zrust_atomic_nand_16_seq_cst") != null);
    try std.testing.expect(std.mem.find(u8, bytes, &.{ 0x02, 0xfc, 0x5f, 0x48, 0x43, 0x00, 0x01, 0x0a, 0xe3, 0x03, 0x23, 0x2a, 0x03, 0xfc, 0x04, 0x48, 0x84, 0xff, 0xff, 0x35, 0xe0, 0x03, 0x02, 0xaa, 0xc0, 0x03, 0x5f, 0xd6 }) != null);
    target.triple = "aarch64-unknown-linux-gnu";
    target.is_like_darwin = false;
    try std.testing.expectEqual(null, try objectBytes(arena, &target, &used, &diagnostic));
    target = fixtureTarget();
    atomics.mark(&used, .{ .op = .max, .bits = 64, .ordering = .seq_cst, .@"volatile" = true });
    try std.testing.expectEqual(null, try objectBytes(arena, &target, &used, &diagnostic));
}
