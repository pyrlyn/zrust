//! AArch64 baseline atomic leaf helper encodings for the existing 64-bit helper ABI.
//! x0 is the naturally aligned pointer, x1 the store value, and x0 the zero-extended load result.
//! Keep this table independent of the object writer so the instruction/order matrix can be tested without LLVM.
const std = @import("std");
const atomics = @import("atomics.zig");

pub const ret: u32 = 0xd65f03c0;
const dmb_ish: u32 = 0xd5033bbf;

pub const Code = struct {
    words: [2]u32,
    len: usize,
};

/// Null means the existing LLVM helper object must handle the set. Do not approximate unsupported widths,
/// ordering combinations or RMW: they retain the existing fallback.
pub fn encode(h: atomics.Helper) ?Code {
    if (h.failure != .relaxed) return null;
    const word: u32 = switch (h.op) {
        .load, .store => access: {
            const width: u32 = switch (h.bits) {
                8 => 0,
                16 => 1,
                32 => 2,
                64 => 3,
                else => return null,
            };
            // Natural alignment is a Rust atomic access precondition. Loads into W0 zero-extend X0;
            // sub-word stores consume only the low bits of W1. LDAR/STLR are baseline Armv8 instructions.
            const base: u32 = if (h.op == .load) switch (h.ordering) {
                .relaxed => 0x39400000, // LDRB W0,[X0]
                .acquire, .seq_cst => 0x08dffc00, // LDARB W0,[X0]
                else => return null,
            } else switch (h.ordering) {
                .relaxed => 0x39000001, // STRB W1,[X0]
                .release, .seq_cst => 0x089ffc01, // STLRB W1,[X0]
                else => return null,
            };
            break :access base | (width << 30);
        },
        .fence, .singlethreadfence => fence: {
            if (h.bits != 0 or h.@"volatile" or h.ordering == .relaxed) return null;
            // The external helper call is a compiler barrier, including a single-thread fence. Ordinary hardware
            // fences use the conservative full inner-shareable DMB for every permitted ordering.
            if (h.op == .singlethreadfence) return .{ .words = .{ ret, 0 }, .len = 1 };
            break :fence dmb_ish;
        },
        else => return null,
    };
    return .{ .words = .{ word, ret }, .len = 2 };
}

/// Choose the native provider only when the *entire* helper set is supported. Do not mix object formats or
/// definitions with the LLVM provider until object/link behavior has a separate mixed-set contract.
pub fn supports(used: *const atomics.Used) bool {
    var count: usize = 0;
    for (used, 0..) |word, w| {
        var bits = word;
        while (bits != 0) : (bits &= bits - 1) {
            const index = w * atomics.word_bits + @ctz(bits);
            if (index >= atomics.helper_count) return false;
            const helper = atomics.Helper.fromIndex(index);
            if (helper.index() != index or encode(helper) == null) return false;
            count += 1;
        }
    }
    return count != 0;
}

test "the whole helper set must be native-supported" {
    var used: atomics.Used = @splat(0);
    try std.testing.expect(!supports(&used));
    atomics.mark(&used, .{ .op = .load, .bits = 64, .ordering = .acquire });
    atomics.mark(&used, .{ .op = .store, .bits = 32, .ordering = .release });
    atomics.mark(&used, .{ .op = .fence, .ordering = .seq_cst });
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .xadd, .bits = 64, .ordering = .relaxed });
    try std.testing.expect(!supports(&used));
}

test "all load/store widths and permitted ordering encodings" {
    const load_relaxed = [_]u32{ 0x39400000, 0x79400000, 0xb9400000, 0xf9400000 };
    const load_ordered = [_]u32{ 0x08dffc00, 0x48dffc00, 0x88dffc00, 0xc8dffc00 };
    const store_relaxed = [_]u32{ 0x39000001, 0x79000001, 0xb9000001, 0xf9000001 };
    const store_ordered = [_]u32{ 0x089ffc01, 0x489ffc01, 0x889ffc01, 0xc89ffc01 };
    for (atomics.widths, 0..) |bits, i| {
        for ([_]bool{ false, true }) |volatile_access| {
            for ([_]atomics.Ordering{ .relaxed, .acquire, .seq_cst }) |order| {
                const code = encode(.{ .op = .load, .bits = bits, .ordering = order, .@"volatile" = volatile_access }).?;
                try std.testing.expectEqual(@as(usize, 2), code.len);
                try std.testing.expectEqualSlices(u32, &.{ if (order == .relaxed) load_relaxed[i] else load_ordered[i], ret }, &code.words);
            }
            for ([_]atomics.Ordering{ .relaxed, .release, .seq_cst }) |order| {
                const code = encode(.{ .op = .store, .bits = bits, .ordering = order, .@"volatile" = volatile_access }).?;
                try std.testing.expectEqualSlices(u32, &.{ if (order == .relaxed) store_relaxed[i] else store_ordered[i], ret }, &code.words);
            }
        }
        try std.testing.expectEqual(null, encode(.{ .op = .load, .bits = bits, .ordering = .release }));
        try std.testing.expectEqual(null, encode(.{ .op = .store, .bits = bits, .ordering = .acquire }));
    }
}

test "fences and refused requests" {
    for ([_]atomics.Ordering{ .acquire, .release, .acq_rel, .seq_cst }) |order| {
        try std.testing.expectEqualDeep(Code{ .words = .{ dmb_ish, ret }, .len = 2 }, encode(.{ .op = .fence, .ordering = order }).?);
        try std.testing.expectEqualDeep(Code{ .words = .{ ret, 0 }, .len = 1 }, encode(.{ .op = .singlethreadfence, .ordering = order }).?);
    }
    try std.testing.expectEqual(null, encode(.{ .op = .fence, .ordering = .relaxed }));
    try std.testing.expectEqual(null, encode(.{ .op = .singlethreadfence, .ordering = .seq_cst, .@"volatile" = true }));
    try std.testing.expectEqual(null, encode(.{ .op = .load, .bits = 128, .ordering = .relaxed }));
    try std.testing.expectEqual(null, encode(.{ .op = .xadd, .bits = 64, .ordering = .seq_cst }));
    try std.testing.expectEqual(null, encode(.{ .op = .cxchg, .bits = 64, .ordering = .acq_rel, .failure = .acquire }));
}
