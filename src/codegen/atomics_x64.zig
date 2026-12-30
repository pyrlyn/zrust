//! x86-64 atomic leaf helper encodings for the 64-bit helper ABI in the System V calling convention: RDI is the
//! naturally aligned pointer, RSI the operand (the expected value of a compare-exchange, whose new value is RDX), and
//! RAX the zero-extended old value. Only instructions of baseline x86-64, caller-saved registers and no stack.
//!
//! Every load of x86-64 is an acquire load, every store a release store and every locked instruction a full barrier,
//! so the orderings differ only in the sequentially consistent store (XCHG) and fence (MFENCE).
//! Keep this table independent of the object writer so the matrix can be tested without LLVM.
const std = @import("std");
const builtin = @import("builtin");
const atomics = @import("atomics.zig");

pub const max_bytes = 32;

/// Null means the LLVM writer must handle the set.
pub fn encode(h: atomics.Helper, buffer: *[max_bytes]u8) ?[]const u8 {
    var c: Code = .{ .bytes = .initBuffer(buffer), .bits = h.bits };
    if (h.op != .cxchg and h.op != .cxchgweak and h.failure != .relaxed) return null;
    switch (h.op) {
        .fence, .singlethreadfence => {
            if (h.bits != 0 or h.@"volatile" or h.ordering == .relaxed) return null;
            // The call is a compiler barrier, which is all the weaker fences and the single-thread one need.
            if (h.op == .fence and h.ordering == .seq_cst) c.raw(&.{ 0x0f, 0xae, 0xf0 }); // MFENCE
            c.raw(&.{ret});
            return c.bytes.items;
        },
        else => if (std.mem.findScalar(u16, &atomics.widths, h.bits) == null) return null,
    }
    if (h.@"volatile" and h.op != .load and h.op != .store) return null;
    switch (h.op) {
        .load => {
            if (h.ordering == .release or h.ordering == .acq_rel) return null;
            c.load();
        },
        .store => switch (h.ordering) {
            .relaxed, .release => c.memory(&.{}, 0x88, rsi), // MOV [RDI],RSI
            .seq_cst => c.memory(&.{}, 0x86, rsi), // XCHG [RDI],RSI
            .acquire, .acq_rel => return null,
        },
        .xchg, .xadd, .xsub => {
            if (h.op == .xsub) c.wide(&.{ 0xf7, 0xde }); // NEG RSI
            if (h.op == .xchg) c.memory(&.{}, 0x86, rsi) else c.memory(&.{ 0xf0, 0x0f }, 0xc0, rsi); // LOCK XADD
            c.extend(rax, rsi, false);
        },
        .cxchg, .cxchgweak => {
            if (h.failure == .release or h.failure == .acq_rel) return null;
            // On a mismatch CMPXCHG leaves the value it found in RAX, writing no more than the width of the access.
            c.extend(rax, rsi, false);
            c.compareExchange();
        },
        .@"and", .nand, .@"or", .xor, .max, .min, .umax, .umin => {
            const signed = h.op == .max or h.op == .min;
            const compared = signed or h.op == .umax or h.op == .umin;
            // The operand comes with whatever the caller left above its width.
            if (compared and h.bits < 32) c.extend(rsi, rsi, signed);
            c.load();
            const again = c.bytes.items.len;
            // A failed CMPXCHG has already loaded the current value into RAX: the loop starts at computing the new one.
            c.extend(rdx, rax, signed);
            c.wide(&.{ switch (h.op) {
                .@"and", .nand => 0x21,
                .@"or" => 0x09,
                .xor => 0x31,
                else => 0x39, // CMP
            }, 0xf2 }); // RDX,RSI
            if (h.op == .nand) c.wide(&.{ 0xf7, 0xd2 }); // NOT RDX
            if (compared) c.wide(&.{ 0x0f, switch (h.op) {
                .max => 0x4c, // CMOVL RDX,RSI
                .min => 0x4f, // CMOVG
                .umax => 0x42, // CMOVB
                else => 0x47, // CMOVA
            }, 0xd6 });
            c.compareExchange();
            const distance = c.bytes.items.len + 2 - again;
            c.raw(&.{ 0x75, @bitCast(-@as(i8, @intCast(distance))) }); // JNE again
        },
        .fence, .singlethreadfence => unreachable,
    }
    c.raw(&.{ret});
    return c.bytes.items;
}

const ret = 0xc3;
const rax = 0;
const rdx = 2;
const rsi = 6;

const Code = struct {
    bytes: std.ArrayList(u8),
    bits: u16,

    fn raw(c: *Code, bytes: []const u8) void {
        c.bytes.appendSliceAssumeCapacity(bytes);
    }

    /// An instruction on whole registers: 64 bits wide with REX.W, else 32, which clears the bits above.
    fn wide(c: *Code, instruction: []const u8) void {
        if (c.bits == 64) c.raw(&.{0x48});
        c.raw(instruction);
    }

    /// An instruction of the width of the access with [RDI] and a register. `opcode` is the 8-bit form, which the one
    /// for the other widths follows. `before` holds a LOCK prefix and the first byte of a two-byte opcode.
    fn memory(c: *Code, before: []const u8, opcode: u8, register: u8) void {
        const lock = @intFromBool(before.len != 0);
        c.raw(before[0..lock]);
        switch (c.bits) {
            8 => if (register == rsi) c.raw(&.{0x40}), // a REX prefix names SIL, not DH
            16 => c.raw(&.{0x66}),
            64 => c.raw(&.{0x48}),
            else => {},
        }
        c.raw(before[lock..]);
        c.raw(&.{ opcode + @intFromBool(c.bits != 8), register << 3 | 7 });
    }

    /// RAX = [RDI], zero-extended.
    fn load(c: *Code) void {
        switch (c.bits) {
            8 => c.raw(&.{ 0x0f, 0xb6, 0x07 }),
            16 => c.raw(&.{ 0x0f, 0xb7, 0x07 }),
            else => c.wide(&.{ 0x8b, 0x07 }),
        }
    }

    /// `to` = the low `bits` of `from`, extended to at least 32 bits.
    fn extend(c: *Code, to: u8, from: u8, signed: bool) void {
        const narrow: u8 = 0xc0 | to << 3 | from;
        const sign: u8 = if (signed) 8 else 0;
        switch (c.bits) {
            8 => {
                if (from == rsi) c.raw(&.{0x40});
                c.raw(&.{ 0x0f, 0xb6 | sign, narrow });
            },
            16 => c.raw(&.{ 0x0f, 0xb7 | sign, narrow }),
            else => c.wide(&.{ 0x89, 0xc0 | from << 3 | to }),
        }
    }

    /// LOCK CMPXCHG [RDI],RDX.
    fn compareExchange(c: *Code) void {
        c.memory(&.{ 0xf0, 0x0f }, 0xb0, rdx);
    }
};

test "fixed encodings" {
    // LLVM's disassembler reads these back as the instructions the comments in `encode` name.
    const Case = struct { helper: atomics.Helper, bytes: []const u8 };
    const cases = [_]Case{
        .{ .helper = .{ .op = .load, .bits = 8, .ordering = .seq_cst }, .bytes = "\x0f\xb6\x07\xc3" },
        .{ .helper = .{ .op = .load, .bits = 64, .ordering = .relaxed, .@"volatile" = true }, .bytes = "\x48\x8b\x07\xc3" },
        .{ .helper = .{ .op = .store, .bits = 8, .ordering = .release }, .bytes = "\x40\x88\x37\xc3" },
        .{ .helper = .{ .op = .store, .bits = 16, .ordering = .seq_cst }, .bytes = "\x66\x87\x37\xc3" },
        .{ .helper = .{ .op = .fence, .ordering = .seq_cst }, .bytes = "\x0f\xae\xf0\xc3" },
        .{ .helper = .{ .op = .fence, .ordering = .acq_rel }, .bytes = "\xc3" },
        .{ .helper = .{ .op = .singlethreadfence, .ordering = .seq_cst }, .bytes = "\xc3" },
    };
    for (cases) |case| {
        var buffer: [max_bytes]u8 = undefined;
        try std.testing.expectEqualSlices(u8, case.bytes, encode(case.helper, &buffer).?);
    }
}

test "refused requests" {
    var buffer: [max_bytes]u8 = undefined;
    for ([_]atomics.Helper{
        .{ .op = .fence, .ordering = .relaxed },
        .{ .op = .singlethreadfence, .ordering = .seq_cst, .@"volatile" = true },
        .{ .op = .load, .bits = 128, .ordering = .relaxed },
        .{ .op = .load, .bits = 64, .ordering = .release },
        .{ .op = .store, .bits = 64, .ordering = .acquire },
        .{ .op = .xadd, .bits = 64, .ordering = .seq_cst, .@"volatile" = true },
        .{ .op = .xadd, .bits = 64, .ordering = .seq_cst, .failure = .acquire },
        .{ .op = .cxchg, .bits = 64, .ordering = .acq_rel, .failure = .release },
    }) |h| try std.testing.expectEqual(null, encode(h, &buffer));
}

fn expectedNew(comptime T: type, op: atomics.Op, old: T, operand: T, new: T) T {
    const S = @Int(.signed, @bitSizeOf(T));
    const a: S = @bitCast(old);
    const b: S = @bitCast(operand);
    return switch (op) {
        .load => old,
        .store, .xchg => operand,
        .xadd => old +% operand,
        .xsub => old -% operand,
        .@"and" => old & operand,
        .nand => ~(old & operand),
        .@"or" => old | operand,
        .xor => old ^ operand,
        .max => @bitCast(@max(a, b)),
        .min => @bitCast(@min(a, b)),
        .umax => @max(old, operand),
        .umin => @min(old, operand),
        .cxchg, .cxchgweak => if (old == operand) new else old,
        .fence, .singlethreadfence => unreachable,
    };
}

test "every sized helper runs: result, memory, its neighbours and the bits above the operands" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;
    const page = try std.posix.mmap(null, std.heap.page_size_max, .{ .READ = true, .WRITE = true, .EXEC = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer std.posix.munmap(page);
    const run: *const fn (*anyopaque, u64, u64) callconv(.{ .x86_64_sysv = .{} }) u64 = @ptrCast(page.ptr);
    const edges = [_]u64{ 0, 1, 2, 0x7f, 0x80, 0xff, 0x7fff, 0x8000, 0xffff, 0x7fff_ffff, 0x8000_0000, 0xffff_ffff, 1 << 63, (1 << 63) - 1, std.math.maxInt(u64) };
    var ran: usize = 0;
    inline for (.{ u8, u16, u32, u64 }) |T| for (std.enums.values(atomics.Op)) |op| {
        for (std.enums.values(atomics.Ordering)) |ordering| for (std.enums.values(atomics.Ordering)) |failure| {
            if (op == .fence or op == .singlethreadfence) continue;
            var buffer: [max_bytes]u8 = undefined;
            const code = encode(.{ .op = op, .bits = @bitSizeOf(T), .ordering = ordering, .failure = failure }, &buffer) orelse continue;
            @memcpy(page[0..code.len], code);
            ran += 1;
            for (edges) |old| for (edges) |operand| {
                const guard: T = 0x5a;
                var cell = [3]T{ guard, @truncate(old), guard };
                const dirt: u64 = if (T == u64) 0 else ~@as(u64, 0) << @bitSizeOf(T);
                const got = run(&cell[1], operand ^ dirt, 0xa5a5_a5a5_a5a5_a5a5);
                if (op != .store) try std.testing.expectEqual(@as(u64, @as(T, @truncate(old))), got);
                const new = expectedNew(T, op, @truncate(old), @truncate(operand), @truncate(@as(u64, 0xa5a5_a5a5_a5a5_a5a5)));
                try std.testing.expectEqual([3]T{ guard, new, guard }, cell);
            };
        };
    };
    // 3 loads, 3 stores, 11 read-modify-writes in 5 orderings, 2 compare-exchanges in 5 × 3.
    try std.testing.expectEqual(4 * (3 + 3 + 11 * 5 + 2 * 15), ran);
}
