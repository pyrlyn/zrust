//! AArch64 baseline atomic leaf helper encodings for the existing 64-bit helper ABI.
//! x0 is the naturally aligned pointer, x1 the store/RMW value, and x0 the zero-extended old result.
//! Keep this table independent of the object writer so the instruction/order matrix can be tested without LLVM.
const std = @import("std");
const atomics = @import("atomics.zig");

pub const ret: u32 = 0xd65f03c0;
const dmb_ish: u32 = 0xd5033bbf;

pub const max_words = 9;
pub const Code = struct {
    words: [max_words]u32 = @splat(0),
    len: usize = 0,

    fn of(instructions: []const u32) Code {
        var code: Code = .{ .len = instructions.len };
        @memcpy(code.words[0..code.len], instructions);
        return code;
    }
};

fn widthField(bits: u16) ?u32 {
    return switch (bits) {
        8 => 0 << 30,
        16 => 1 << 30,
        32 => 2 << 30,
        64 => 3 << 30,
        else => null,
    };
}

/// LDXR/LDAXR W2,[X0] and STXR/STLXR W4,W3,[X0] of the width and ordering of a read-modify-write.
fn exclusivePair(h: atomics.Helper) ?struct { load: u32, store: u32 } {
    const width = widthField(h.bits) orelse return null;
    const acquire: bool = switch (h.ordering) { .acquire, .acq_rel, .seq_cst => true, else => false };
    const release: bool = switch (h.ordering) { .release, .acq_rel, .seq_cst => true, else => false };
    return .{
        .load = (if (acquire) @as(u32, 0x085ffc02) else 0x085f7c02) | width,
        .store = (if (release) @as(u32, 0x0804fc03) else 0x08047c03) | width,
    };
}

/// Baseline Armv8 exclusive loop for exchange, wrapping arithmetic and bitwise operations, returning the old value. The LDXR/LDAXR writes W2
/// for narrow widths (zero-extended); arithmetic in W3 truncates naturally, and STXR/STLXR stores only its width.
/// X0 remains the pointer until after a successful store. W4 is the nonoverlapping exclusive-store status.
/// No stack or calls, only caller-saved registers. Strong RMW retries on failed reservation.
fn rmw(h: atomics.Helper) ?Code {
    if (h.@"volatile") return null;
    const exclusive = exclusivePair(h) orelse return null;
    const sf: u32 = if (h.bits == 64) 0x80000000 else 0;
    const operation: u32 = (switch (h.op) {
        .xadd => @as(u32, 0x0b010043), // ADD W3,W2,W1
        .xsub => 0x4b010043, // SUB W3,W2,W1
        .xchg => 0x2a0103e3, // MOV W3,W1
        .@"and", .nand => 0x0a010043, // AND W3,W2,W1
        .@"or" => 0x2a010043, // ORR W3,W2,W1
        .xor => 0x4a010043, // EOR W3,W2,W1
        else => unreachable,
    }) | sf;
    if (h.op == .nand) return Code.of(&.{
        exclusive.load, operation,
        0x2a2303e3 | sf, // MVN W3,W3 (bitwise complement of AND)
        exclusive.store,
        0x35ffff84, // CBNZ W4,-16
        0xaa0203e0,
        ret,
    });
    return Code.of(&.{
        exclusive.load, operation, exclusive.store,
        0x35ffffa4, // CBNZ W4, -12 (back to the exclusive load)
        0xaa0203e0, // MOV X0,X2 (old value, zero-extended by narrow load)
        ret,
    });
}

/// Strong comparison (also valid for the weak helper ABI): return the observed old bits, including on failure.
/// X1 is expected and X2 replacement; X3 holds the zero-extended exclusive load. Use an extended-register
/// compare for narrow expected values so upper ABI bits cannot produce false failures. Mismatch clears the
/// reservation without modifying memory. Failed exclusive stores retry from the load.
fn cas(h: atomics.Helper) ?Code {
    if (h.@"volatile") return null;
    const width = widthField(h.bits) orelse return null;
    if (h.failure == .release or h.failure == .acq_rel) return null;
    const acquire = h.ordering == .acquire or h.ordering == .acq_rel or h.ordering == .seq_cst or
        h.failure == .acquire or h.failure == .seq_cst;
    const release = h.ordering == .release or h.ordering == .acq_rel or h.ordering == .seq_cst or h.failure == .seq_cst;
    const load: u32 = (if (acquire) @as(u32, 0x085ffc03) else 0x085f7c03) | width;
    const store: u32 = (if (release) @as(u32, 0x0804fc02) else 0x08047c02) | width;
    const compare: u32 = switch (h.bits) {
        8 => 0x6b21007f, // CMP W3,W1,UXTB
        16 => 0x6b21207f, // CMP W3,W1,UXTH
        32 => 0x6b01007f, // CMP W3,W1
        64 => 0xeb01007f, // CMP X3,X1
        else => unreachable,
    };
    return Code.of(&.{
        load, compare,
        0x54000081, // B.NE +16 (CLREX)
        store,
        0x35ffff84, // CBNZ W4,-16 (retry load)
        0x14000002, // B +8 (return old value)
        0xd5033f5f, // CLREX: comparison failed, no store
        0xaa0303e0, // MOV X0,X3
        ret,
    });
}

/// Signed and unsigned minimum and maximum: the exclusive loop of `rmw`, with a comparison that picks the new value.
/// The operand comes with whatever the caller left above its width, so narrow comparisons extend it (UXTB, SXTH, ...);
/// the exclusive load zero-extends the old value, which a signed narrow comparison sign-extends into W3 first.
fn minMax(h: atomics.Helper) ?Code {
    if (h.@"volatile") return null;
    const exclusive = exclusivePair(h) orelse return null;
    const signed = h.op == .max or h.op == .min;
    const sf: u32 = if (h.bits == 64) 0x80000000 else 0;
    const select: u32 = (switch (h.op) {
        .max => @as(u32, 0x1a81c043), // CSEL W3,W2,W1,GT
        .min => 0x1a81b043, // CSEL W3,W2,W1,LT
        .umax => 0x1a818043, // CSEL W3,W2,W1,HI
        .umin => 0x1a813043, // CSEL W3,W2,W1,LO
        else => unreachable,
    }) | sf;
    if (signed and h.bits < 32) return Code.of(&.{
        exclusive.load,
        if (h.bits == 8) 0x13001c43 else 0x13003c43, // SXTB/SXTH W3,W2
        if (h.bits == 8) 0x6b21807f else 0x6b21a07f, // CMP W3,W1,SXTB/SXTH
        select,
        exclusive.store,
        0x35ffff64, // CBNZ W4,-20
        0xaa0203e0, // MOV X0,X2
        ret,
    });
    return Code.of(&.{
        exclusive.load,
        switch (h.bits) {
            8 => 0x6b21005f, // CMP W2,W1,UXTB
            16 => 0x6b21205f, // CMP W2,W1,UXTH
            else => 0x6b01005f | sf, // CMP W2,W1
        },
        select,
        exclusive.store,
        0x35ffff84, // CBNZ W4,-16
        0xaa0203e0, // MOV X0,X2
        ret,
    });
}

/// Null means the existing LLVM helper object must handle the set. Do not approximate unsupported widths,
/// or ordering combinations: they retain the existing fallback.
pub fn encode(h: atomics.Helper) ?Code {
    if (h.op == .cxchg or h.op == .cxchgweak) return cas(h);
    if (h.failure != .relaxed) return null;
    const word: u32 = switch (h.op) {
        .load, .store => access: {
            const width = widthField(h.bits) orelse return null;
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
            break :access base | width;
        },
        .xadd, .xsub, .xchg, .@"and", .nand, .@"or", .xor => return rmw(h),
        .max, .min, .umax, .umin => return minMax(h),
        .fence, .singlethreadfence => fence: {
            if (h.bits != 0 or h.@"volatile" or h.ordering == .relaxed) return null;
            // The external helper call is a compiler barrier, including a single-thread fence. Ordinary hardware
            // fences use the conservative full inner-shareable DMB for every permitted ordering.
            if (h.op == .singlethreadfence) return Code.of(&.{ret});
            break :fence dmb_ish;
        },
        .cxchg, .cxchgweak => unreachable,
    };
    return Code.of(&.{ word, ret });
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
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .xsub, .bits = 16, .ordering = .seq_cst });
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .cxchg, .bits = 64, .ordering = .seq_cst });
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .nand, .bits = 64, .ordering = .seq_cst });
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .max, .bits = 64, .ordering = .seq_cst });
    try std.testing.expect(supports(&used));
    atomics.mark(&used, .{ .op = .max, .bits = 64, .ordering = .seq_cst, .@"volatile" = true });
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
                try std.testing.expectEqualSlices(u32, &.{ if (order == .relaxed) load_relaxed[i] else load_ordered[i], ret }, code.words[0..code.len]);
            }
            for ([_]atomics.Ordering{ .relaxed, .release, .seq_cst }) |order| {
                const code = encode(.{ .op = .store, .bits = bits, .ordering = order, .@"volatile" = volatile_access }).?;
                try std.testing.expectEqualSlices(u32, &.{ if (order == .relaxed) store_relaxed[i] else store_ordered[i], ret }, code.words[0..code.len]);
            }
        }
        try std.testing.expectEqual(null, encode(.{ .op = .load, .bits = bits, .ordering = .release }));
        try std.testing.expectEqual(null, encode(.{ .op = .store, .bits = bits, .ordering = .acquire }));
    }
}

test "fences and refused requests" {
    for ([_]atomics.Ordering{ .acquire, .release, .acq_rel, .seq_cst }) |order| {
        try std.testing.expectEqualDeep(Code.of(&.{ dmb_ish, ret }), encode(.{ .op = .fence, .ordering = order }).?);
        try std.testing.expectEqualDeep(Code.of(&.{ret}), encode(.{ .op = .singlethreadfence, .ordering = order }).?);
    }
    try std.testing.expectEqual(null, encode(.{ .op = .fence, .ordering = .relaxed }));
    try std.testing.expectEqual(null, encode(.{ .op = .singlethreadfence, .ordering = .seq_cst, .@"volatile" = true }));
    try std.testing.expectEqual(null, encode(.{ .op = .load, .bits = 128, .ordering = .relaxed }));
    try std.testing.expectEqual(null, encode(.{ .op = .xadd, .bits = 64, .ordering = .seq_cst, .@"volatile" = true }));
    try std.testing.expectEqual(null, encode(.{ .op = .cxchg, .bits = 64, .ordering = .acq_rel, .failure = .release }));
}

test "exclusive RMW encodings for every width, operation and ordering" {
    // Independent llvm-mc AArch64 output, fixed ABI registers. Baseline LLVM lowering uses these same
    // acquire/release exclusive-instruction pairs for all five orderings (no LSE or outline helpers).
    const relaxed_load = [_]u32{ 0x085f7c02, 0x485f7c02, 0x885f7c02, 0xc85f7c02 };
    const acquire_load = [_]u32{ 0x085ffc02, 0x485ffc02, 0x885ffc02, 0xc85ffc02 };
    const relaxed_store = [_]u32{ 0x08047c03, 0x48047c03, 0x88047c03, 0xc8047c03 };
    const release_store = [_]u32{ 0x0804fc03, 0x4804fc03, 0x8804fc03, 0xc804fc03 };
    const Pair = struct { order: atomics.Ordering, acquire: bool, release: bool };
    const pairs = [_]Pair{
        .{ .order = .relaxed, .acquire = false, .release = false },
        .{ .order = .acquire, .acquire = true, .release = false },
        .{ .order = .release, .acquire = false, .release = true },
        .{ .order = .acq_rel, .acquire = true, .release = true },
        .{ .order = .seq_cst, .acquire = true, .release = true },
    };
    for (atomics.widths, 0..) |bits, i| {
        for (pairs) |pair| for ([_]atomics.Op{ .xadd, .xsub }) |op| {
            const code = encode(.{ .op = op, .bits = bits, .ordering = pair.order }).?;
            const opcode: u32 = if (op == .xadd)
                (if (bits == 64) 0x8b010043 else 0x0b010043)
            else if (bits == 64) 0xcb010043 else 0x4b010043;
            try std.testing.expectEqualSlices(u32, &.{
                if (pair.acquire) acquire_load[i] else relaxed_load[i], opcode,
                if (pair.release) release_store[i] else relaxed_store[i],
                0x35ffffa4, 0xaa0203e0, ret,
            }, code.words[0..code.len]);
        };
    }
    try std.testing.expectEqual(null, encode(.{ .op = .xsub, .bits = 128, .ordering = .relaxed }));
}

test "exclusive CAS widths and all success/failure order pairs" {
    // Fixed-register independent llvm-mc encodings; failure may be stronger than the success ordering in Rust.
    const orders = [_]atomics.Ordering{ .relaxed, .acquire, .release, .acq_rel, .seq_cst };
    const failures = [_]atomics.Ordering{ .relaxed, .acquire, .seq_cst };
    const loads = [_]u32{ 0x085f7c03, 0x485f7c03, 0x885f7c03, 0xc85f7c03 };
    const stores = [_]u32{ 0x08047c02, 0x48047c02, 0x88047c02, 0xc8047c02 };
    const compares = [_]u32{ 0x6b21007f, 0x6b21207f, 0x6b01007f, 0xeb01007f };
    for (atomics.widths, 0..) |bits, i| {
        for (orders, 0..) |success, si| for (failures, 0..) |failure, fi| {
            const acquire = si == 1 or si >= 3 or fi != 0;
            const release = si >= 2 or fi == 2;
            for ([_]atomics.Op{ .cxchg, .cxchgweak }) |op| {
                const code = encode(.{ .op = op, .bits = bits, .ordering = success, .failure = failure }).?;
                try std.testing.expectEqualSlices(u32, &.{
                    loads[i] | (if (acquire) @as(u32, 0x8000) else 0), compares[i],
                    0x54000081, stores[i] | (if (release) @as(u32, 0x8000) else 0),
                    0x35ffff84, 0x14000002, 0xd5033f5f, 0xaa0303e0, ret,
                }, code.words[0..code.len]);
                for ([_]atomics.Ordering{ .release, .acq_rel }) |invalid| {
                    try std.testing.expectEqual(null, encode(.{ .op = op, .bits = bits, .ordering = success, .failure = invalid }));
                }
            }
        };
    }
    try std.testing.expectEqual(null, encode(.{ .op = .cxchgweak, .bits = 128, .ordering = .relaxed }));
    try std.testing.expectEqual(null, encode(.{ .op = .cxchgweak, .bits = 64, .ordering = .relaxed, .@"volatile" = true }));
}

test "exchange and bitwise RMW encodings across widths and orderings" {
    const ops = [_]atomics.Op{ .xchg, .@"and", .@"or", .xor, .nand };
    // Independent llvm-mc words for each W-register operation (set sf for X-register).
    const operations = [_]u32{ 0x2a0103e3, 0x0a010043, 0x2a010043, 0x4a010043, 0x0a010043 };
    for (atomics.widths, 0..) |bits, width_index| {
        const width: u32 = @as(u32, @intCast(width_index)) << 30;
        const sf: u32 = if (bits == 64) 0x80000000 else 0;
        for ([_]atomics.Ordering{ .relaxed, .release, .acquire, .acq_rel, .seq_cst }, 0..) |order, i| {
            const load = width | @as(u32, if (i >= 2) 0x085ffc02 else 0x085f7c02);
            const store = width | @as(u32, if (i == 1 or i >= 3) 0x0804fc03 else 0x08047c03);
            for (ops, operations) |op, word| {
                const code = encode(.{ .op = op, .bits = bits, .ordering = order }).?;
                if (op == .nand) {
                    try std.testing.expectEqualSlices(u32, &.{ load, word | sf, 0x2a2303e3 | sf, store,
                        0x35ffff84, 0xaa0203e0, ret }, code.words[0..code.len]);
                } else {
                    try std.testing.expectEqualSlices(u32, &.{ load, word | sf, store, 0x35ffffa4,
                        0xaa0203e0, ret }, code.words[0..code.len]);
                }
            }
        }
    }
    for (ops) |op| {
        try std.testing.expectEqual(null, encode(.{ .op = op, .bits = 128, .ordering = .relaxed }));
        try std.testing.expectEqual(null, encode(.{ .op = op, .bits = 64, .ordering = .relaxed, .@"volatile" = true }));
    }
}

test "minimum and maximum encodings across widths and orderings" {
    // Words of the system assembler, fixed ABI registers.
    const Case = struct { op: atomics.Op, select: u32 };
    const cases = [_]Case{
        .{ .op = .max, .select = 0x1a81c043 },  .{ .op = .min, .select = 0x1a81b043 },
        .{ .op = .umax, .select = 0x1a818043 }, .{ .op = .umin, .select = 0x1a813043 },
    };
    const unsigned_compares = [_]u32{ 0x6b21005f, 0x6b21205f, 0x6b01005f, 0xeb01005f };
    for (atomics.widths, 0..) |bits, width_index| {
        const width: u32 = @as(u32, @intCast(width_index)) << 30;
        const sf: u32 = if (bits == 64) 0x80000000 else 0;
        for ([_]atomics.Ordering{ .relaxed, .release, .acquire, .acq_rel, .seq_cst }, 0..) |order, i| {
            const load = width | @as(u32, if (i >= 2) 0x085ffc02 else 0x085f7c02);
            const store = width | @as(u32, if (i == 1 or i >= 3) 0x0804fc03 else 0x08047c03);
            for (cases) |case| {
                const code = encode(.{ .op = case.op, .bits = bits, .ordering = order }).?;
                const words = code.words[0..code.len];
                if ((case.op == .max or case.op == .min) and bits < 32) {
                    try std.testing.expectEqualSlices(u32, &.{
                        load,        if (bits == 8) 0x13001c43 else 0x13003c43, if (bits == 8) 0x6b21807f else 0x6b21a07f,
                        case.select, store,                                     0x35ffff64,
                        0xaa0203e0,  ret,
                    }, words);
                } else {
                    try std.testing.expectEqualSlices(u32, &.{
                        load, unsigned_compares[width_index], case.select | sf, store, 0x35ffff84, 0xaa0203e0, ret,
                    }, words);
                }
            }
        }
    }
    for (cases) |case| {
        try std.testing.expectEqual(null, encode(.{ .op = case.op, .bits = 128, .ordering = .relaxed }));
        try std.testing.expectEqual(null, encode(.{ .op = case.op, .bits = 64, .ordering = .relaxed, .@"volatile" = true }));
    }
}
