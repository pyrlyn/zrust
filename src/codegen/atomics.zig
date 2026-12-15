//! Atomics in what zjit compiles. zjit has no atomic instructions, so an atomic intrinsic becomes a call of a small
//! helper function (`__zrust_atomic_xadd_32_acquire`, ...) that does just that access, and `zrust-codegen` writes the
//! helpers a crate used into one more object file of the crate (`--helpers`). Initially LLVM wrote every object;
//! native supported leaf sets now use the native writer. A helper is weak / `linkonce_odr` and hidden: the crates of a program may each have one of the same name, and the linker keeps one.
//!
//! This file is what both halves of the code generator know of the helpers: which there are, how they are named and
//! which of them the units of this process call. `atomics_native.zig` writes supported leaf sets natively;
//! `atomics_llvm.zig`, in the library that holds LLVM, writes every remaining set.
//!
//! Every helper takes and returns 64-bit integers, whatever the width of the access, and truncates or zero-extends
//! inside: the caller never depends on how the platform passes narrower integers. A compare-exchange returns what was
//! in memory, and the caller compares it with what it expected; the weak form is the strong one, which a weak
//! compare-exchange is allowed to be (it may fail spuriously, it need not).

const std = @import("std");

const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;

/// What a helper does: the name of the intrinsic without `atomic_`.
pub const Op = enum {
    load,
    store,
    xchg,
    xadd,
    xsub,
    @"and",
    nand,
    @"or",
    xor,
    max,
    min,
    umax,
    umin,
    cxchg,
    cxchgweak,
    fence,
    singlethreadfence,

    /// The generic argument that holds the ordering: after the type, and after the type of the operand of the
    /// arithmetic ones, which has one of its own (as in `intrinsics.zig`).
    pub fn orderingArg(op: Op) usize {
        return switch (op) {
            .fence, .singlethreadfence => 0,
            .load, .store, .xchg, .max, .min, .umax, .umin, .cxchg, .cxchgweak => 1,
            .xadd, .xsub, .@"and", .nand, .@"or", .xor => 2,
        };
    }

    /// The values the intrinsic is passed.
    pub fn operands(op: Op) usize {
        return switch (op) {
            .fence, .singlethreadfence => 0,
            .load => 1,
            .cxchg, .cxchgweak => 3,
            else => 2,
        };
    }

    fn sized(op: Op) bool {
        return op != .fence and op != .singlethreadfence;
    }
};

/// `core::intrinsics::AtomicOrdering`, by its discriminant.
pub const Ordering = enum(u8) {
    relaxed = 0,
    release = 1,
    acquire = 2,
    acq_rel = 3,
    seq_cst = 4,
};

/// The widths of an access zjit makes a helper for; 128-bit atomics stay refused.
pub const widths = [_]u16{ 8, 16, 32, 64 };
const ordering_count = @typeInfo(Ordering).@"enum".field_names.len;
const op_count = @typeInfo(Op).@"enum".field_names.len;
/// A sized op has one of `widths`; a fence has none, and the slot of the first.
const width_count = widths.len;
/// A compare-exchange has an ordering for failure too; every other op the slot of the first.
pub const helper_count = op_count * width_count * ordering_count * ordering_count * 2;

pub const word_bits = 64;
/// How many words hold a bit for every helper.
pub const helper_words = std.math.divCeil(usize, helper_count, word_bits) catch unreachable;
/// A set of helpers: a bit for each, by its index.
pub const Used = [helper_words]u64;

/// Adds `h` to `used`.
pub fn mark(used: *Used, h: Helper) void {
    const i = h.index();
    used[i / word_bits] |= @as(u64, 1) << @intCast(i % word_bits);
}

pub const Helper = struct {
    op: Op,
    /// Bits of the access; 0 for a fence.
    bits: u16 = 0,
    ordering: Ordering,
    /// The ordering of a failed compare-exchange.
    failure: Ordering = .relaxed,
    /// A volatile load or store.
    @"volatile": bool = false,

    pub fn index(h: Helper) usize {
        const width: usize = if (h.op.sized()) std.mem.findScalar(u16, &widths, h.bits).? else 0;
        var i: usize = @intFromEnum(h.op);
        i = i * width_count + width;
        i = i * ordering_count + @intFromEnum(h.ordering);
        i = i * ordering_count + @intFromEnum(h.failure);
        return i * 2 + @intFromBool(h.@"volatile");
    }

    pub fn fromIndex(at: usize) Helper {
        var i = at;
        const is_volatile = i % 2 == 1;
        i /= 2;
        const failure: Ordering = @enumFromInt(i % ordering_count);
        i /= ordering_count;
        const ordering: Ordering = @enumFromInt(i % ordering_count);
        i /= ordering_count;
        const width = i % width_count;
        i /= width_count;
        const op: Op = @enumFromInt(i);
        return .{ .op = op, .bits = if (op.sized()) widths[width] else 0, .ordering = ordering, .failure = failure, .@"volatile" = is_volatile };
    }

    /// The symbol, the same in every crate for the same helper.
    pub fn name(h: Helper, buffer: []u8) []const u8 {
        var writer: std.Io.Writer = .fixed(buffer);
        writer.print(symbol_prefix ++ "{s}", .{@tagName(h.op)}) catch unreachable;
        if (h.op.sized()) writer.print("_{d}", .{h.bits}) catch unreachable;
        writer.print("_{s}", .{@tagName(h.ordering)}) catch unreachable;
        if (h.op == .cxchg or h.op == .cxchgweak) writer.print("_{s}", .{@tagName(h.failure)}) catch unreachable;
        if (h.@"volatile") writer.writeAll("_volatile") catch unreachable;
        return writer.buffered();
    }
};

/// Long enough for every helper's name.
pub const name_max = 64;

/// What the name of every helper starts with; an object file may put an underscore before it (Mach-O does).
pub const symbol_prefix = "__zrust_atomic_";

/// The helper a symbol names, if it names one: the inverse of `Helper.name`.
pub fn parseName(symbol: []const u8) ?Helper {
    const start = std.mem.find(u8, symbol, symbol_prefix) orelse return null;
    var rest = symbol[start + symbol_prefix.len ..];
    const op = takeTag(Op, &rest) orelse return null;
    var h: Helper = .{ .op = op, .ordering = .relaxed };
    if (op.sized()) {
        const end = std.mem.findScalar(u8, rest, '_') orelse return null;
        h.bits = std.fmt.parseInt(u16, rest[0..end], 10) catch return null;
        if (std.mem.findScalar(u16, &widths, h.bits) == null) return null;
        rest = rest[end + 1 ..];
    }
    h.ordering = takeTag(Ordering, &rest) orelse return null;
    if (op == .cxchg or op == .cxchgweak) h.failure = takeTag(Ordering, &rest) orelse return null;
    if (std.mem.eql(u8, rest, "volatile")) {
        h.@"volatile" = true;
    } else if (rest.len != 0) return null;
    // Names that only look like one, such as a `_volatile` fence, are not helpers.
    var buffer: [name_max]u8 = undefined;
    return if (std.mem.eql(u8, h.name(&buffer), symbol[start..])) h else null;
}

/// The longest tag of `E` that `rest.*` starts with, as a whole word, and `rest.*` past it and the `_` after it.
fn takeTag(comptime E: type, rest: *[]const u8) ?E {
    var found: ?E = null;
    var found_len: usize = 0;
    inline for (@typeInfo(E).@"enum".field_names) |tag| {
        if (tag.len > found_len and std.mem.startsWith(u8, rest.*, tag) and
            (rest.len == tag.len or rest.*[tag.len] == '_'))
        {
            found = @field(E, tag);
            found_len = tag.len;
        }
    }
    const tag = found orelse return null;
    rest.* = rest.*[@min(found_len + 1, rest.len)..];
    return tag;
}

/// The helpers the units of this process call, shared by its threads.
pub const Registry = struct {
    used: [helper_words]std.atomic.Value(u64) = @splat(.init(0)),
    /// What the helpers are compiled for: the target of the first unit that called one.
    target_state: std.atomic.Value(u8) = .init(target_unset),
    target: schema.Target = undefined,

    const target_unset = 0;
    const target_writing = 1;
    const target_set = 2;

    pub fn add(r: *Registry, h: Helper) void {
        const i = h.index();
        _ = r.used[i / word_bits].fetchOr(@as(u64, 1) << @intCast(i % word_bits), .monotonic);
    }

    /// Records what the helpers are compiled for, once: the target, the CPU and the relocation model are the crate's,
    /// the same in every unit. The copy lives as long as the process.
    pub fn noteTarget(r: *Registry, source: *const schema.Module) error{OutOfMemory}!void {
        const results = std.heap.page_allocator;
        if (r.target_state.load(.acquire) != target_unset) return;
        if (r.target_state.cmpxchgStrong(target_unset, target_writing, .acquire, .monotonic) != null) return;
        var t = source.target;
        t.triple = try results.dupe(u8, t.triple);
        t.llvm_target = try results.dupe(u8, t.llvm_target);
        t.data_layout = try results.dupe(u8, t.data_layout);
        t.cpu = try results.dupe(u8, t.cpu);
        t.features = try results.dupe(u8, t.features);
        r.target = t;
        r.target_state.store(target_set, .release);
    }

    /// Adds every helper of `used`: those of an object that is not compiled now, taken from the object cache or an
    /// earlier build.
    pub fn merge(r: *Registry, used: *const Used) void {
        for (&r.used, used) |*word, more| _ = word.fetchOr(more, .monotonic);
    }

    /// The helpers used so far. Only after every unit is done does it hold them all.
    pub fn snapshot(r: *const Registry) Used {
        var used: Used = undefined;
        for (&used, &r.used) |*word, *shared| word.* = shared.load(.monotonic);
        return used;
    }

    pub fn hasTarget(r: *const Registry) bool {
        return r.target_state.load(.acquire) == target_set;
    }

    pub fn empty(r: *const Registry) bool {
        for (&r.used) |*word| if (word.load(.monotonic) != 0) return false;
        return true;
    }
};

/// Whether atomics become helper calls: `zrust-codegen --helpers` was told where to write the helpers. Otherwise zjit
/// refuses them, as it did before it had helpers.
pub var enabled = false;

/// The helpers of this process.
pub var registry: Registry = .{};

test "a helper's index names it back" {
    var buffer: [name_max]u8 = undefined;
    const cases = [_]Helper{
        .{ .op = .load, .bits = 8, .ordering = .acquire },
        .{ .op = .store, .bits = 64, .ordering = .release, .@"volatile" = true },
        .{ .op = .cxchgweak, .bits = 16, .ordering = .acq_rel, .failure = .acquire },
        .{ .op = .singlethreadfence, .ordering = .seq_cst },
        .{ .op = .umin, .bits = 32, .ordering = .relaxed },
    };
    for (cases) |h| {
        try std.testing.expect(h.index() < helper_count);
        try std.testing.expectEqualDeep(h, Helper.fromIndex(h.index()));
    }
    try std.testing.expectEqualStrings("__zrust_atomic_cxchgweak_16_acq_rel_acquire", cases[2].name(&buffer));
    try std.testing.expectEqualStrings("__zrust_atomic_store_64_release_volatile", cases[1].name(&buffer));
    try std.testing.expectEqualStrings("__zrust_atomic_singlethreadfence_seq_cst", cases[3].name(&buffer));
}

test parseName {
    var buffer: [name_max]u8 = undefined;
    for (0..helper_count) |i| {
        const h = Helper.fromIndex(i);
        // Indices no helper has: a fence with a width (which `index` does not count), an ordering for failure on
        // anything but a compare-exchange, a volatile access that is not a load or a store.
        const exchange = h.op == .cxchg or h.op == .cxchgweak;
        if (h.index() != i or (!exchange and h.failure != .relaxed)) continue;
        const symbol = h.name(&buffer);
        try std.testing.expectEqualDeep(h, parseName(symbol).?);
        // Mach-O's underscore.
        var prefixed: [name_max + 1]u8 = undefined;
        prefixed[0] = '_';
        @memcpy(prefixed[1..][0..symbol.len], symbol);
        try std.testing.expectEqualDeep(h, parseName(prefixed[0 .. symbol.len + 1]).?);
    }
    try std.testing.expectEqual(null, parseName("memcpy"));
    try std.testing.expectEqual(null, parseName("__zrust_atomic_load_24_acquire"));
    try std.testing.expectEqual(null, parseName("__zrust_atomic_load_32_acquire_extra"));
}
