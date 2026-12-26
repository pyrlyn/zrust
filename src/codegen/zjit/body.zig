//! Lowers one MIR body to zjit IR: an `ir.Func` built block by block, with no text in between.
//!
//! The lowering is the one of `function.zig` without LLVM: a local lives in a frame slot, and every use reads or
//! writes it there. A scalar is loaded into a virtual register as a 64-bit integer (extended as its type is signed or
//! not) or as an `f32`/`f64`, worked on, and stored back with the width of its type, which is what wraps it. Anything
//! else is so many bytes, copied from place to place.
//!
//! A scalar local that is only read and written, never borrowed or reached into, is no memory at all: it is kept in
//! a virtual register of its own, in the form a load would give it (`registerLocals`). zjit does not optimize a
//! function compiled into an object, so this is what keeps a loop counter out of memory in an unoptimized build.
//!
//! zjit has no instructions for some of what MIR does; those are built from the ones it has (comparisons into a
//! boolean are branches, unsigned 64-bit division is a few signed steps). What cannot be built is refused.

const std = @import("std");

const codegen = @import("../../codegen.zig");
const schema = @import("../../zrmir/schema.zig");
const zrmir = @import("../../zrmir.zig");
const function = @import("../function.zig");
const consts = @import("../consts.zig");
const zjit = @import("../zjit.zig");
const atomics = @import("../atomics.zig");
const native_barrier = @import("../native_barrier.zig");
const ir = @import("pyrlyn_jit").ir;

const Unit = zjit.Unit;
const VReg = ir.VReg;

/// The largest alignment zjit gives a frame slot. A local that asks for more gets a larger slot, and its address is
/// rounded up.
const slot_align_max = 16;
/// The variant a coroutine is in before it first runs (`CoroutineArgs::UNRESUMED`).
const unresumed = 0;

/// Copies of up to this many bytes are made of loads and stores; longer ones call `memcpy`.
const inline_copy_max = 64;
/// How many calls deep, and how many statements and terminators a callee's body has at most, for it to be lowered in
/// place of its call (`Body.inlinable`).
const inline_depth_max = 8;
const inline_statements_max = 256;
/// Bytes in a word, a pointer and a general-purpose register.
const word = zjit.pointer_bytes;
/// Integer argument registers of AAPCS64: arguments past them go on the stack.
const gp_arg_regs_aarch64 = 8;
const fp_arg_regs_aarch64 = 8;
/// The bit that is the sign of a float of either width, as an integer of that width.
const f32_sign = 0x8000_0000;
const f64_sign: i64 = std.math.minInt(i64);

/// A local kept in a register: `v` holds its value as a load of `kind` from memory would give it, extended to 64
/// bits.
const Held = struct {
    v: VReg,
    kind: schema.Scalar,
};

/// A pair of scalars kept in two registers: the result and the overflow flag of a checked operator, read field by
/// field. `b_offset` is where the second would be in memory.
const HeldPair = struct {
    a: Held,
    b: Held,
    b_offset: u64,
};

/// How a body uses its locals, for `Body.registerLocals`: it clears `kept` of a local used as memory.
const Uses = struct {
    kept: []bool,
    written: []bool,
    /// Which locals are pairs `registerLocals` may keep: written whole by a checked operator, read field by field.
    pairs: []const bool,
    mentions: []u32,
    second_reads: []u32,
    /// In a cleanup block: no local it names is kept.
    everything: bool = false,
    /// Whether the body calls `catch_unwind`.
    catches: bool = false,

    const Context = enum {
        /// Its value is read.
        value,
        /// A value is assigned to it.
        written,
        /// A checked operator assigns its result and overflow flag to it.
        checked,
        /// It is used as memory: borrowed, dropped, or read as an enum or an array.
        memory,
    };

    fn place(uses: *Uses, p: *const schema.Place, context: Context) void {
        const at = p.local.index();
        for (p.projection) |element| switch (element) {
            .index => |index| uses.named(index.local.index()),
            else => {},
        };
        uses.named(at);
        if (uses.pairs[at]) {
            const field: ?u32 = if (p.projection.len == 1 and p.projection[0] == .field) p.projection[0].field.index else null;
            if (field != null and context == .value) {
                if (field.? == 1) uses.second_reads[at] += 1;
            } else if (p.projection.len == 0 and context == .checked) {
                uses.written[at] = true;
            } else uses.kept[at] = false;
            return;
        }
        if (p.projection.len != 0) {
            // A place behind the pointer in the local reads the local; one inside it is memory.
            if (p.projection[0] != .deref) uses.kept[at] = false;
            return;
        }
        switch (context) {
            .value => {},
            .written, .checked => uses.written[at] = true,
            .memory => uses.kept[at] = false,
        }
    }

    fn named(uses: *Uses, local: usize) void {
        uses.mentions[local] += 1;
        if (uses.everything) uses.kept[local] = false;
    }

    fn operand(uses: *Uses, o: *const schema.Operand) void {
        switch (o.*) {
            .copy, .move => |*p| uses.place(p, .value),
            .constant, .runtime_checks => {},
        }
    }

    fn statement(uses: *Uses, s: *const schema.Statement) void {
        switch (s.kind) {
            .assign => |*assign| {
                // A transmute stores the bits of one type as another, which takes memory: zjit has no instruction
                // that reads a float's bits as an integer.
                // A shared reborrow is one too: its type is not that of the place it copies.
                const transmuted = assign.rvalue == .reborrow or (assign.rvalue == .cast and assign.rvalue.cast.kind == .transmute);
                const context: Context = if (transmuted) .memory else if (assign.rvalue == .checked_binary_op) .checked else .written;
                uses.place(&assign.place, context);
                switch (assign.rvalue) {
                    .use => |*o| uses.operand(o),
                    .repeat => |*repeat| uses.operand(&repeat.operand),
                    .ref => |*ref| uses.place(&ref.place, .memory),
                    .reborrow => |*reborrow| uses.place(&reborrow.place, .memory),
                    .address_of => |*raw| uses.place(&raw.place, .memory),
                    .thread_local_ref => {},
                    .len => |*p| uses.place(p, .memory),
                    .cast => |*cast| uses.operand(&cast.operand),
                    inline .binary_op, .checked_binary_op => |*op| {
                        uses.operand(&op.left);
                        uses.operand(&op.right);
                    },
                    .unary_op => |*op| uses.operand(&op.operand),
                    .discriminant => |*p| uses.place(p, .memory),
                    .aggregate => |*aggregate| for (aggregate.operands) |*o| uses.operand(o),
                    .copy_for_deref => |*p| uses.place(p, .value),
                }
            },
            .set_discriminant => |*set| uses.place(&set.place, .memory),
            .storage_live, .storage_dead => {},
            .assume => |*o| uses.operand(o),
            .copy_nonoverlapping => |*copy| {
                uses.operand(&copy.src);
                uses.operand(&copy.dst);
                uses.operand(&copy.count);
            },
        }
    }

    fn terminator(uses: *Uses, t: *const schema.Terminator) void {
        switch (t.kind) {
            .goto, .@"resume", .abort, .@"unreachable" => {},
            .@"return" => uses.named(0),
            .switch_int => |*switch_int| uses.operand(&switch_int.discr),
            .drop => |*drop| uses.place(&drop.place, .memory),
            .call => |*call| {
                uses.operand(&call.func);
                for (call.args) |*o| uses.operand(o);
                uses.place(&call.destination, .written);
                switch (call.callee) {
                    .intrinsic => |intrinsic| if (std.mem.eql(u8, intrinsic.name, "catch_unwind")) {
                        uses.catches = true;
                    },
                    else => {},
                }
            },
            .assert => |*assert| {
                uses.operand(&assert.cond);
                switch (assert.msg) {
                    .bounds_check => |*check| {
                        uses.operand(&check.len);
                        uses.operand(&check.index);
                    },
                    .overflow => |*overflow| {
                        uses.operand(&overflow.left);
                        uses.operand(&overflow.right);
                    },
                    .misaligned_pointer_dereference => |*misaligned| {
                        uses.operand(&misaligned.required);
                        uses.operand(&misaligned.found);
                    },
                    inline .overflow_neg, .division_by_zero, .remainder_by_zero, .invalid_enum_construction => |*one| uses.operand(&one.operand),
                    .resumed_after_return, .resumed_after_panic, .resumed_after_drop, .null_pointer_dereference, .null_reference_constructed => {},
                }
            },
            .inline_asm => |*inline_asm| for (inline_asm.operands) |*o| {
                if (o.in_value) |*in| uses.operand(in);
                if (o.out_place) |*out| uses.place(out, .memory);
            },
        }
    }
};

/// A pointer: a frame slot or a virtual register, and a distance from it.
const Addr = struct {
    base: Base,
    disp: i64 = 0,

    const Base = union(enum) {
        slot: u32,
        /// A slot of more than `slot_align_max` bytes of alignment, whose address is rounded up where it is used:
        /// kept in a register, the address would be live into the landing pads of the function.
        aligned: struct { slot: u32, @"align": u64 },
        vreg: VReg,
        /// A local that is the value in a register, not memory (`registerLocals`): only `loadScalar` and
        /// `storeScalar` reach it, and it has no address.
        held: Held,
        /// A pair kept in two registers (`registerLocals`): its halves are at offsets 0 and `b_offset`.
        held_pair: HeldPair,
    };

    fn offset(a: Addr, by: u64) Addr {
        return .{ .base = a.base, .disp = a.disp +% @as(i64, @bitCast(by)) };
    }
};

/// Where a value lives, as `function.Place`.
const Place = struct {
    addr: Addr,
    ty: schema.TypeId,
    layout: *const schema.Layout,
    /// What the wide pointer the place was reached through carries: a length or a vtable.
    extra: ?VReg = null,
    /// The variant an enum is seen as.
    variant: ?u32 = null,
};

const Value = struct { v: VReg, kind: schema.Scalar };

/// A SIMD vector in memory, seen as its lanes. A vector is in a register only where a call passes it, so an operation
/// zjit has no vector form for is built from the loads, operations and stores of its lanes.
const Lanes = struct {
    /// Based on a register (`Body.lanesOf`), so that reaching a lane is no instruction of its own.
    addr: Addr,
    element: schema.Scalar,
    count: u64,
    /// The bytes of a lane, which is also how far apart two lanes are.
    stride: u64,

    /// More lanes than any vector register holds bytes: such a vector is left to LLVM, not unrolled.
    const max = 64;

    fn at(l: Lanes, lane: u64) Addr {
        return l.addr.offset(lane * l.stride);
    }

    fn bits(l: Lanes) u32 {
        return @intCast(l.stride * bits_per_byte);
    }

    /// A lane as the bits it holds, whatever they mean: an unsigned integer of its size.
    fn raw(l: Lanes) schema.Scalar {
        return unsignedOf(l.stride);
    }

    fn bytes(l: Lanes) u64 {
        return l.count * l.stride;
    }

    /// All the bits of a lane.
    fn all(l: Lanes) u64 {
        return @as(u64, std.math.maxInt(u64)) >> @intCast(@bitSizeOf(u64) - l.bits());
    }
};

/// The bytes of a vector a register at a time: pieces of 8, 4, 2 and 1 bytes, the largest first. A lane is one of
/// those sizes too, so a piece is a whole number of lanes.
const Pieces = struct {
    total: u64,
    done: u64 = 0,

    const Piece = struct {
        at: u64,
        bytes: u64,

        /// All the bits of the piece.
        fn all(p: Piece) u64 {
            return @as(u64, std.math.maxInt(u64)) >> @intCast((@sizeOf(u64) - p.bytes) * bits_per_byte);
        }
    };

    fn next(p: *Pieces) ?Piece {
        const left = p.total - p.done;
        if (left == 0) return null;
        const bytes: u64 = if (left >= 8) 8 else if (left >= 4) 4 else if (left >= 2) 2 else 1;
        defer p.done += bytes;
        return .{ .at = p.done, .bytes = bytes };
    }
};

/// Bit `bit` of every lane of `stride` bytes in `bytes` bytes.
fn everyLane(bytes: u64, stride: u64, bit: u32) u64 {
    var out: u64 = 0;
    var at: u64 = 0;
    while (at < bytes) : (at += stride) out |= @as(u64, 1) << @intCast(at * bits_per_byte + bit);
    return out;
}

/// An unsigned integer of `bytes` bytes.
fn unsignedOf(bytes: u64) schema.Scalar {
    return .{ .primitive = .{ .int = .{ .bits = @intCast(bytes * bits_per_byte), .signed = false } }, .valid_range = null };
}

/// A comparison not yet made into a boolean: `x cond y`.
const Condition = struct { cond: ir.CondCode, x: VReg, y: VReg };

const Read = union(enum) {
    nothing,
    scalar: Value,
    memory: Place,
};

/// The type a virtual register holds.
const Ty = enum {
    i64,
    f32,
    f64,
    v4i32,
    v2i64,
    v4f32,
    v2f64,

    fn asIr(t: Ty) ir.Type {
        return switch (t) {
            .i64 => .i64,
            .f32 => .f32,
            .f64 => .f64,
            .v4i32 => .v4i32,
            .v2i64 => .v2i64,
            .v4f32 => .v4f32,
            .v2f64 => .v2f64,
        };
    }

    fn isVector(t: Ty) bool {
        return t.asIr().isVector();
    }
};

/// Layout evidence for each ABI register. Exact direct scalars, the halves of scalar pairs, single-register casts and
/// casts to whole words or floats participate in the packed path; casts to several narrow integers retain their refusal,
/// and cannot mix with a packed stack argument.
const ArgShape = struct {
    narrow: bool = false,
    stack_known: bool = true,
    meta: ir.ArgAbi = .{},

    fn legacy(narrow: bool) ArgShape {
        return .{ .narrow = narrow, .stack_known = false };
    }
};

/// How a `load` or a `store` moves a value: the type of the register, and for an integer the width it has in memory
/// and whether a load extends it with its sign.
const Access = struct {
    ty: ir.Type = .i64,
    width: ir.Width = .w64,
    signed: bool = false,

    /// A whole register: a 64-bit integer or a pointer.
    const word: Access = .{};

    /// An integer of `bytes` bytes, null for a size no register has.
    fn int(bytes: u64, signed: bool) ?Access {
        return switch (bytes) {
            1 => .{ .width = .w8, .signed = signed },
            2 => .{ .width = .w16, .signed = signed },
            4 => .{ .width = .w32, .signed = signed },
            // The whole register is read: there is nothing to extend.
            8 => .word,
            else => null,
        };
    }
};

/// Where a jump goes, while the block it names may not be written yet. zjit numbers the blocks of a function in the
/// order they are written and a jump holds such a number, so a jump is made with a `Ref` in its place and `Blocks`
/// puts the number there once every block is written. A label of `Body.label` is its own `Ref`.
const Ref = packed struct(u32) {
    index: Index,
    kind: Kind,

    const Index = u30;
    /// `none` is what is left of `ir.no_block`, which is no jump at all.
    const Kind = enum(u2) { label, block, pad, none };
    const index_max = std.math.maxInt(Index);

    fn of(kind: Kind, index: usize) u32 {
        return @bitCast(Ref{ .index = @truncate(index), .kind = kind });
    }
};

/// What zjit's text IR refused of a function, which this file wrote before it built the IR directly. What it refused
/// is still refused, so that the same functions are compiled.
pub const Rejection = error{ Syntax, UnknownLabel, DuplicateLabel, Overflow, TooManyArgs, BadVReg };

/// What `lower` made of a body: the function, and why zjit is not to be given it, if it is not.
pub const Lowered = struct {
    func: ir.Func,
    rejected: ?Rejection,
};

/// The name every function has in its IR: the object names it by its symbol.
const func_name = "f";
/// The name of the block a function starts in.
const entry_name = "entry";

/// The blocks of a function in the order they are written, and which of them each `Ref` names.
const Blocks = struct {
    /// By kind and index: the block, or `ir.no_block` before it is written.
    placed: [kinds]std.ArrayList(u32) = @splat(.empty),

    /// The kinds that name a block: the ones before `none`.
    const kinds = @backingInt(Ref.Kind.none);
    /// The name a block has where the IR is printed (a failure quotes it): a letter for its kind, and its index.
    const letters: [kinds]u8 = .{ 'z', 'b', 'p' };
    const name_max = 1 + std.fmt.count("{d}", .{Ref.index_max});

    /// Adds the block `ref` names to `f`, after the ones it has. A second block of the same name is not added.
    fn add(blocks: *Blocks, arena: std.mem.Allocator, f: *ir.Func, ref: u32) (error{OutOfMemory} || Rejection)!u32 {
        const r: Ref = @bitCast(ref);
        if (r.kind == .none) return error.Syntax;
        const placed = &blocks.placed[@backingInt(r.kind)];
        if (r.index >= placed.items.len) try placed.appendNTimes(arena, ir.no_block, r.index + 1 - placed.items.len);
        if (placed.items[r.index] != ir.no_block) return error.DuplicateLabel;
        var name: [name_max]u8 = undefined;
        const block = try f.addBlock(std.fmt.bufPrint(&name, "{c}{d}", .{ letters[@backingInt(r.kind)], r.index }) catch unreachable);
        placed.items[r.index] = block;
        return block;
    }

    fn blockOf(blocks: *const Blocks, ref: u32) Rejection!u32 {
        const r: Ref = @bitCast(ref);
        if (r.kind == .none) return error.UnknownLabel;
        const placed = blocks.placed[@backingInt(r.kind)].items;
        if (r.index >= placed.len or placed[r.index] == ir.no_block) return error.UnknownLabel;
        return placed[r.index];
    }

    /// Puts the number of its block in the place of every `Ref` in `f`, and `symbols[i]` in the place of symbol `i`
    /// (null: the symbols stay as they are).
    fn resolve(blocks: *const Blocks, f: *ir.Func, symbols: ?[]const u32) Rejection!void {
        for (f.blocks.items) |*block| for (block.ops.items) |*o| switch (o.*) {
            .br => |*target| target.* = try blocks.blockOf(target.*),
            .cbr => |*c| {
                c.then = try blocks.blockOf(c.then);
                c.@"else" = try blocks.blockOf(c.@"else");
            },
            .call => |*c| {
                if (c.unwind != ir.no_block) c.unwind = try blocks.blockOf(c.unwind);
                if (symbols) |map| if (c.sym != ir.no_sym) {
                    c.sym = map[c.sym];
                };
            },
            .addr => |*a| if (symbols) |map| {
                a.sym = map[a.sym];
            },
            else => {},
        };
    }
};

/// Makes `name` the first symbol of `f` and its personality routine, where zjit's text IR had it: the `personality`
/// line came before every instruction. Returns the new index of every symbol, for `Blocks.resolve`.
fn personalityFirst(f: *ir.Func, name: []const u8) error{OutOfMemory}![]const u32 {
    const old = f.symbols.items.len;
    const map = try f.alloc().alloc(u32, old);
    const found: usize = for (f.symbols.items, 0..) |s, i| {
        if (std.mem.eql(u8, s.name, name)) break i;
    } else old;
    // The ones before it move up by one; it is first; the ones after it stay.
    for (map, 0..) |*to, i| to.* = @intCast(if (i < found) i + 1 else if (i == found) 0 else i);
    const symbol: ir.Symbol = if (found < old) f.symbols.orderedRemove(found) else .{ .name = try f.alloc().dupe(u8, name) };
    try f.symbols.insert(f.alloc(), 0, symbol);
    f.personality = 0;
    return map;
}

/// Exact vector layout crossing the ABI, retaining the real lane primitive.
/// Existing typed vectors or opt-in opaque vector carriers, never GP words.
const Vector = struct { ty: Ty, element: schema.Scalar, count: u64, shape: ?ir.VectorShape = null };

/// In `count` registers of `unit` bytes each, whatever the Rust type is made of: integer ones, or floating-point ones
/// for a C struct of up to four floats of one format. `unit` is a power of two: an integer of 3, 5, 6 or 7 bytes has a
/// register of the next size up.
const Cast = struct { unit: u64, count: u64, ty: Ty = .i64 };

/// How a value travels between a caller and a callee, as `abi.Passed`.
const Passed = union(enum) {
    ignore,
    direct: schema.Scalar,
    vector: Vector,
    pair: Pair,
    cast: Cast,
    /// In memory, by a pointer aligned to this.
    indirect: u64,
    /// A 128-bit integer: in two integer registers, low half first (on AArch64 other than Apple's an even-numbered
    /// pair).
    wide,

    const Pair = @FieldType(schema.ValueRepr, "scalar_pair");
};

const boolean: schema.Scalar = .{ .primitive = .bool, .valid_range = null };
/// The bits of a 128-bit integer, which zjit keeps as two 64-bit halves in memory, low half first.
const wide_bits = 128;
const half_bytes = 8;
/// Integer argument registers of System V x86-64.
const gp_arg_regs_x86_64 = 6;
/// The shift amounts of a 128-bit integer are taken modulo its width.
const wide_shift_mask = wide_bits - 1;
/// What names an atomic intrinsic.
const atomic_prefix = "atomic_";
/// The generic argument of an atomic load or store that says whether it is volatile, after the type and the ordering.
const volatile_arg = 2;
const bits_per_byte = 8;
/// The bits of a C `int` in a 64-bit register.
const c_int_mask: i64 = 0xffff_ffff;
/// The masks and the multiplier of a population count (Hacker's Delight 5-2).
const pop_mask_1: i64 = 0x5555_5555_5555_5555;
const pop_mask_2: i64 = 0x3333_3333_3333_3333;
const pop_mask_4: i64 = 0x0f0f_0f0f_0f0f_0f0f;
const pop_bytes_sum: i64 = 0x0101_0101_0101_0101;
const pop_sum_shift = 56;
/// For each width 1, 2, 4, ... 32: the low field of every pair of fields of that width (`bitReverse`).
const reverse_masks = [_]i64{ pop_mask_1, pop_mask_2, pop_mask_4, 0x00ff_00ff_00ff_00ff, 0x0000_ffff_0000_ffff, 0x0000_0000_ffff_ffff };
/// The bit a 64-bit register is shifted right by to spread its sign over all of it.
const sign_shift = 63;
const usize_kind: schema.Scalar = .{ .primitive = .{ .int = .{ .bits = 64, .signed = false } }, .valid_range = null };

pub fn lower(u: *Unit, item: *const schema.Function, fn_abi: *const schema.FnAbi) codegen.Error!Lowered {
    var b: Body = .{
        .u = u,
        .mir = &item.body,
        .fn_abi = fn_abi,
        .track_caller = item.track_caller,
        .name = u.source.symbols[item.symbol.index()].name,
        .func = .init(u.arena),
    };
    errdefer b.func.deinit();
    b.lowerBody() catch |err| {
        if (err == error.CodegenFailed) {
            // What the body could not get past (its signature, say) is the last of its refusals.
            if (u.reporting()) try b.record();
            if (!u.reporting()) if (b.at) |at| {
                u.diagnostic.message = try std.fmt.allocPrint(u.arena, "bb{d}[{d}]: {s}", .{ at.block, at.statement, u.diagnostic.message });
            };
        }
        return err;
    };
    // The refusals are recorded; a body with holes in it is of no use.
    if (b.refused) return error.CodegenFailed;
    try b.finish();
    return .{ .func = b.func, .rejected = b.rejected };
}

const Body = struct {
    u: *Unit,
    mir: *const schema.Body,
    fn_abi: *const schema.FnAbi,
    track_caller: bool,
    /// The function being built. Its jumps hold a `Ref` each until `finish`.
    func: ir.Func,
    blocks: Blocks = .{},
    /// The block the instructions go to, once there is one.
    cur: ?u32 = null,
    /// The first thing zjit's text IR would have refused of the function. The lowering goes on past it, as it did
    /// when the text was only read afterwards: a refusal of the body itself comes first.
    rejected: ?Rejection = null,
    params: std.ArrayList(Ty) = .empty,
    /// By parameter: checked direct scalar stack layout, or a legacy ABI shape.
    param_shapes: std.ArrayList(ArgShape) = .empty,
    vector_shapes: std.ArrayList(?ir.VectorShape) = .empty,
    ret_ty: Ty = .i64,
    /// The type of the second register of a pair the function returns (`ret2`).
    ret_ty2: ?Ty = null,
    /// The next virtual register; the parameters come first.
    next: VReg = 0,
    labels: u32 = 0,
    locals: []Place = &.{},
    ret: Passed = .ignore,
    /// The pointer the caller passed for a result returned in memory (`sret`), which is returned again. It is loaded
    /// anew in every block from `ret_pointer_slot`: a register live across blocks would be live into landing pads.
    ret_pointer: ?VReg = null,
    ret_pointer_slot: ?Addr = null,
    /// The landing pads, written after the blocks.
    pads: std.ArrayList(Pad) = .empty,
    /// Where a landing pad leaves the exception it caught, for the `resume` that passes it on.
    caught: ?Addr = null,
    /// Where the location of the caller is kept, in a function that is given it.
    location_slot: ?Addr = null,
    at: ?struct { block: usize, statement: usize } = null,
    /// The symbol of the function, for a refusal to name.
    name: []const u8,
    /// The statement or terminator being lowered, for a refusal to quote.
    current: Current = .none,
    /// The argument or result whose pass mode was refused, for a refusal outside any statement to quote.
    refused_abi: ?*const schema.ArgAbi = null,
    /// Whether a refusal was recorded and the lowering went on past it (`ZRUST_ZJIT_VERBOSE=2`).
    refused: bool = false,
    /// Which position is to be said before the next instruction.
    lines: Lines = .{},
    /// By local, how many places name it, and how many read the second half of a pair (`Uses`).
    mentions: []const u32 = &.{},
    second_reads: []const u32 = &.{},
    /// Whether the statement being lowered may leave its comparison to the terminator after it (`fusible`), and the
    /// comparison it left.
    fusing: bool = false,
    fused: ?Condition = null,
    /// The call whose callee's body is being lowered in its place (`lowerInlined`), null in the function's own body.
    frame: ?*const Frame = null,

    /// A callee's body lowered where it is called: where its blocks and its result are, and what the call was.
    const Frame = struct {
        /// The label of the callee's first block; the others follow it (`blockRef`).
        first_label: u32,
        /// Where the call goes on once the callee returns, and the place its result goes to.
        after: u32,
        destination: Place,
        /// What an unwinding call of the callee that leaves it to its caller does: what unwinding out of the call did.
        unwind: schema.UnwindAction,
        /// The position of the call, which the callee's instructions are at (`locate`).
        site: ?Position,
        symbol: schema.SymbolId,
        depth: u32,
        outer: ?*const Frame,
    };

    const Current = union(enum) {
        none,
        statement: *const schema.Statement,
        terminator: *const schema.Terminator,
    };

    /// A landing pad: what a callee throws lands there, and goes on to a cleanup block or ends the program.
    const Pad = struct {
        label: u32,
        action: union(enum) {
            cleanup: schema.BlockId,
            terminate: schema.SymbolId,
            /// `catch_unwind`: the catch function is called with the data pointer and what was caught, the result
            /// slot set to 1, and the code goes on at the label `done`.
            caught: struct { data: Addr, catch_fn: Addr, result: Addr, done: u32 },
        },
    };

    fn unsupported(b: *const Body, comptime what: []const u8, args: anytype) codegen.Error {
        return b.u.unsupported(what, args);
    }

    /// After a statement or a terminator failed with `err`: when every refusal is reported, records it and lets the
    /// lowering go on with the next one. Anything else is passed on.
    fn keepGoing(b: *Body, err: codegen.Error) codegen.Error!void {
        if (err != error.CodegenFailed or !b.u.reporting()) return err;
        try b.record();
        b.refused = true;
    }

    /// Records the refusal in the diagnostic, at the block and statement being lowered.
    fn record(b: *Body) codegen.Error!void {
        const u = b.u;
        const span: ?schema.SpanId, const snippet: ?[]const u8 = switch (b.current) {
            .none => .{ null, if (b.refused_abi) |arg| try zjit.snippetOf(u.arena, arg.mode) else null },
            .statement => |statement| .{ statement.span, try zjit.snippetOf(u.arena, statement.kind) },
            .terminator => |terminator| .{ terminator.span, try zjit.snippetOf(u.arena, terminator.kind) },
        };
        try u.record(.{
            .item = b.name,
            .at = if (b.at) |at| .{ .block = at.block, .statement = at.statement } else null,
            .span = if (span) |id| try u.spanText(id) else null,
            .reason = u.diagnostic.message,
            .snippet = snippet,
        });
    }

    fn malformed(b: *const Body, comptime what: []const u8, args: anytype) codegen.Error {
        return b.u.malformed(what, args);
    }

    // ---- IR -------------------------------------------------------------------------------------------------------

    /// Notes that zjit's text IR would have refused the function, and lets the lowering go on (`rejected`).
    fn reject(b: *Body, err: Rejection) void {
        if (b.rejected == null) b.rejected = err;
    }

    /// `value` as the narrower integer an instruction holds it in. The text was read back into such an integer, and
    /// a number it had no room for refused the function.
    fn fit(b: *Body, comptime T: type, value: anytype) T {
        return std.math.cast(T, value) orelse {
            b.reject(error.Overflow);
            return 0;
        };
    }

    /// Adds an instruction to the block being written.
    fn emit(b: *Body, o: ir.Op) codegen.Error!void {
        try b.flushLoc();
        // An instruction before the first block was no IR.
        const block = b.cur orelse return b.reject(error.Syntax);
        b.func.emit(block, o) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyArgs, error.BadVReg => |refused| b.reject(refused),
        };
    }

    fn vreg(b: *Body) VReg {
        defer b.next += 1;
        return b.next;
    }

    /// A place to jump to that `bind` puts in the code later.
    fn label(b: *Body) u32 {
        defer b.labels += 1;
        return Ref.of(.label, b.labels);
    }

    fn bind(b: *Body, l: u32) codegen.Error!void {
        try b.startBlock(l);
    }

    /// Starts the block `ref` names: the instructions that follow go to it.
    fn startBlock(b: *Body, ref: u32) codegen.Error!void {
        // A position not said yet belongs to the block before, where the text said it before the name of this one.
        try b.flushLoc();
        b.cur = b.blocks.add(b.u.arena, &b.func, ref) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |refused| return b.reject(refused),
        };
    }

    fn goTo(b: *Body, target: u32) codegen.Error!void {
        try b.emit(.{ .br = target });
    }

    /// Goes to `then` where `x <cond> y` holds, otherwise to `otherwise`.
    fn goIf(b: *Body, cond: ir.CondCode, x: VReg, y: VReg, then: u32, otherwise: u32) codegen.Error!void {
        try b.emit(.{ .cbr = .{ .cond = cond, .a = x, .b = y, .then = then, .@"else" = otherwise } });
    }

    /// The symbol `name` as the function knows it.
    fn symbolRef(b: *Body, name: []const u8, direct: bool) codegen.Error!u32 {
        // The text named a symbol after an `@`, and nothing after it was no name.
        if (name.len == 0) b.reject(error.Syntax);
        return b.func.symbol(name, direct);
    }

    /// Gives the function its signature and its personality routine, and its jumps the blocks they go to.
    fn finish(b: *Body) codegen.Error!void {
        const f = &b.func;
        f.name = func_name;
        f.params = b.fit(u32, b.params.items.len);
        // What the text could name: zjit's compilers have seen no more.
        if (f.params > ir.max_text_vregs or f.num_vregs > ir.max_text_vregs) b.reject(error.Overflow);
        if (b.labels > Ref.index_max) b.reject(error.Overflow);
        f.num_vregs = @max(f.num_vregs, f.params);
        const typed_signature = b.ret_ty != .i64 or b.ret_ty2 != null or for (b.params.items) |t| {
            if (t != .i64) break true;
        } else false;
        if (typed_signature) {
            const types = try f.alloc().alloc(ir.Type, b.params.items.len);
            for (types, b.params.items) |*to, t| to.* = t.asIr();
            f.param_types = types;
            f.ret_ty = b.ret_ty.asIr();
            if (b.ret_ty2) |t| f.ret2_ty = t.asIr();
        }
        f.sret_param = b.ret_pointer_slot != null;
        if (b.vector_shapes.items.len != 0 or f.ret_shape != null) f.vector_shapes = b.vector_shapes.items;
        var symbols: ?[]const u32 = null;
        if (b.pads.items.len != 0) {
            const personality = b.u.source.eh_personality orelse return b.malformed("landing pads without a personality", .{});
            _ = try b.u.named(personality);
            if (personality.len == 0) b.reject(error.Syntax);
            symbols = try personalityFirst(f, personality);
        }
        b.blocks.resolve(f, symbols) catch |err| b.reject(err);
    }

    fn constant(b: *Body, value: i64) codegen.Error!VReg {
        const v = b.vreg();
        try b.emit(.{ .@"const" = .{ .dst = v, .imm = value } });
        return v;
    }

    fn arith(b: *Body, how: ir.Arith, x: VReg, y: VReg) codegen.Error!VReg {
        const v = b.vreg();
        try b.emit(.{ .arith = .{ .op = how, .dst = v, .a = x, .b = y } });
        return v;
    }

    fn arithImm(b: *Body, how: ir.Arith, x: VReg, imm: i64) codegen.Error!VReg {
        return b.arith(how, x, try b.constant(imm));
    }

    fn load(b: *Body, dst: VReg, how: Access, base: VReg, disp: anytype) codegen.Error!void {
        try b.emit(.{ .load = .{ .dst = dst, .base = base, .disp = b.fit(i32, disp), .ty = how.ty, .width = how.width, .signed = how.signed } });
    }

    fn store(b: *Body, how: Access, base: VReg, disp: anytype, src: VReg) codegen.Error!void {
        try b.emit(.{ .store = .{ .base = base, .disp = b.fit(i32, disp), .src = src, .ty = how.ty, .width = how.width } });
    }

    /// A volatile load: zjit makes it one load of its width, once and in order, and never merges or drops it.
    fn loadVolatile(b: *Body, dst: VReg, how: Access, base: VReg, disp: anytype) codegen.Error!void {
        try b.emit(.{ .load = .{ .dst = dst, .base = base, .disp = b.fit(i32, disp), .ty = how.ty, .width = how.width, .signed = how.signed, .@"volatile" = true } });
    }

    fn storeVolatile(b: *Body, how: Access, base: VReg, disp: anytype, src: VReg) codegen.Error!void {
        try b.emit(.{ .store = .{ .base = base, .disp = b.fit(i32, disp), .src = src, .ty = how.ty, .width = how.width, .@"volatile" = true } });
    }

    fn fconst(b: *Body, dst: VReg, t: Ty, bits: u64) codegen.Error!void {
        // The bits of an `f32` are 32.
        if (t == .f32) _ = b.fit(u32, bits);
        try b.emit(.{ .fconst = .{ .dst = dst, .ty = t.asIr(), .bits = bits } });
    }

    /// Jumps to the code after a call that does not return, which never runs: zjit asks every block to end in a jump.
    fn deadEnd(b: *Body) codegen.Error!void {
        const l = b.label();
        try b.goTo(l);
        try b.bind(l);
        try b.goTo(l);
    }

    // ---- Memory ---------------------------------------------------------------------------------------------------

    /// A frame slot of `size` bytes aligned to `alignment`.
    fn slot(b: *Body, size: u64, alignment: u64) codegen.Error!Addr {
        const al = @max(alignment, 1);
        if (al <= slot_align_max) {
            const index = try b.func.addSlot(.{ .size = b.fit(u32, @max(size, 1)), .@"align" = b.fit(u32, al) });
            return .{ .base = .{ .slot = index } };
        }
        // Room to round the address up to the alignment.
        const index = try b.func.addSlot(.{ .size = b.fit(u32, size + al - slot_align_max), .@"align" = slot_align_max });
        return .{ .base = .{ .aligned = .{ .slot = index, .@"align" = al } } };
    }

    /// The address of an over-aligned slot (`Addr.Base.aligned`): the slot's, rounded up to the alignment.
    fn alignedSlotAddress(b: *Body, index: u32, alignment: u64) codegen.Error!VReg {
        const start = try b.slotAddress(index);
        const rounded = try b.arithImm(.add, start, @intCast(alignment - 1));
        return b.arithImm(.@"and", rounded, -@as(i64, @intCast(alignment)));
    }

    fn slotAddress(b: *Body, index: u32) codegen.Error!VReg {
        const v = b.vreg();
        try b.emit(.{ .slot = .{ .dst = v, .index = index } });
        return v;
    }

    /// The base register of an address and a displacement that fits an instruction.
    fn based(b: *Body, a: Addr) codegen.Error!struct { VReg, i32 } {
        const base = switch (a.base) {
            .slot => |index| try b.slotAddress(index),
            .aligned => |aligned| try b.alignedSlotAddress(aligned.slot, aligned.@"align"),
            .vreg => |v| v,
            .held, .held_pair => return b.malformed("a local kept in a register is used as memory", .{}),
        };
        if (std.math.cast(i32, a.disp)) |disp| return .{ base, disp };
        return .{ try b.arithImm(.add, base, a.disp), 0 };
    }

    /// The address as a value.
    fn pointer(b: *Body, a: Addr) codegen.Error!VReg {
        const base, const disp = try b.based(a);
        if (disp == 0) return base;
        return b.arithImm(.add, base, disp);
    }

    /// How a scalar of this kind is loaded and stored, and the type of the register it is in.
    fn accessOf(b: *const Body, kind: schema.Scalar) codegen.Error!struct { Access, Ty } {
        return switch (kind.primitive) {
            .bool => .{ .{ .width = .w8 }, .i64 },
            .int => |int| switch (int.bits) {
                8, 16, 32, 64 => .{ Access.int(int.bits / bits_per_byte, int.signed).?, .i64 },
                else => b.unsupported("an integer of {d} bits", .{int.bits}),
            },
            .pointer => .{ .word, .i64 },
            .float => |float| switch (float.format) {
                .f32 => .{ .{ .ty = .f32 }, .f32 },
                .f64 => .{ .{ .ty = .f64 }, .f64 },
                else => b.unsupported("the float format `{s}`", .{@tagName(float.format)}),
            },
        };
    }

    fn tyOf(b: *const Body, kind: schema.Scalar) codegen.Error!Ty {
        _, const ty = try b.accessOf(kind);
        return ty;
    }

    fn loadScalar(b: *Body, at: Addr, kind: schema.Scalar) codegen.Error!Value {
        const how, _ = try b.accessOf(kind);
        const from = try b.halfOf(at);
        if (from.base == .held) {
            const in_register = from.base.held;
            try b.heldFits(from, how);
            // A copy: what is read must not change when the local is written later in the same statement.
            const v = b.vreg();
            const own, _ = try b.accessOf(in_register.kind);
            if (own.signed == how.signed) try b.emit(.{ .copy = .{ .dst = v, .src = in_register.v } }) else try b.extendInto(v, in_register.v, how);
            return .{ .v = v, .kind = kind };
        }
        const base, const disp = try b.based(from);
        const v = b.vreg();
        try b.load(v, how, base, disp);
        return .{ .v = v, .kind = kind };
    }

    fn storeScalar(b: *Body, value: Value, at: Addr, kind: schema.Scalar) codegen.Error!void {
        // A float goes only where a float of the same width belongs; integers, booleans and pointers are one class
        // here, and the store takes the width of the place.
        if (isFloat(value.kind) or isFloat(kind)) {
            if (!std.meta.eql(value.kind.primitive, kind.primitive)) return b.malformed("a value of one kind is assigned to a place of another", .{});
        }
        const how, _ = try b.accessOf(kind);
        const into = try b.halfOf(at);
        if (into.base == .held) {
            try b.heldFits(into, how);
            const own, _ = try b.accessOf(into.base.held.kind);
            return b.extendInto(into.base.held.v, value.v, own);
        }
        const base, const disp = try b.based(into);
        try b.store(how, base, disp, value.v);
    }

    /// The register of the half of a pair kept in registers that an address is at; any other address as it is.
    fn halfOf(b: *Body, at: Addr) codegen.Error!Addr {
        const pair = switch (at.base) {
            .held_pair => |pair| pair,
            else => return at,
        };
        if (at.disp == 0) return .{ .base = .{ .held = pair.a } };
        if (at.disp == pair.b_offset) return .{ .base = .{ .held = pair.b } };
        return b.malformed("a part of a pair kept in registers that is neither of its halves", .{});
    }

    /// Refuses an access to a local kept in a register that a load or a store of its memory would not be: one at an
    /// offset into it, or of another size or type.
    fn heldFits(b: *Body, at: Addr, how: Access) codegen.Error!void {
        const own, _ = try b.accessOf(at.base.held.kind);
        if (at.disp != 0 or own.ty != how.ty or own.width != how.width) {
            return b.malformed("a local kept in a register is accessed as a value of another size", .{});
        }
    }

    /// Sets `dst` to what a store of `src` as `how` and a load back would give: the low bits it keeps, extended as
    /// the load extends them.
    fn extendInto(b: *Body, dst: VReg, src: VReg, how: Access) codegen.Error!void {
        const bits: i64 = switch (how.width) {
            .w8 => 8,
            .w16 => 16,
            .w32 => 32,
            .w64 => return b.emit(.{ .copy = .{ .dst = dst, .src = src } }),
        };
        if (!how.signed) {
            const mask = try b.constant((@as(i64, 1) << @intCast(bits)) - 1);
            return b.emit(.{ .arith = .{ .op = .@"and", .dst = dst, .a = src, .b = mask } });
        }
        const shift = try b.constant(64 - bits);
        const up = try b.arith(.shl, src, shift);
        try b.emit(.{ .arith = .{ .op = .sar, .dst = dst, .a = up, .b = shift } });
    }

    fn loadPair(b: *Body, from: Addr, pair: Passed.Pair) codegen.Error![2]Value {
        return .{ try b.loadScalar(from, pair.a), try b.loadScalar(from.offset(pair.b_offset), pair.b) };
    }

    fn storePair(b: *Body, into: Addr, pair: Passed.Pair, x: Value, y: Value) codegen.Error!void {
        try b.storeScalar(x, into, pair.a);
        try b.storeScalar(y, into.offset(pair.b_offset), pair.b);
    }

    /// MIR never assigns a value to a place that overlaps it.
    fn copyBytes(b: *Body, into: Addr, from: Addr, size: u64) codegen.Error!void {
        if (size == 0) return;
        if (size > inline_copy_max) {
            const n = try b.constant(@intCast(size));
            _ = try b.callC("memcpy", &.{ try b.pointer(into), try b.pointer(from), n }, .i64);
            return;
        }
        const chunks = [_]u64{ 8, 4, 2, 1 };
        const src_base, const src_disp = try b.based(from);
        const dst_base, const dst_disp = try b.based(into);
        var done: u64 = 0;
        for (chunks) |bytes| {
            const how = Access.int(bytes, false).?;
            while (size - done >= bytes) : (done += bytes) {
                const v = b.vreg();
                const at: i64 = @intCast(done);
                try b.load(v, how, src_base, src_disp + at);
                try b.store(how, dst_base, dst_disp + at, v);
            }
        }
    }

    /// The halves of a pair that are each one load and one store (neither a 128-bit integer).
    fn narrowPair(layout: *const schema.Layout) ?@FieldType(schema.ValueRepr, "scalar_pair") {
        const pair = switch (layout.repr) {
            .scalar_pair => |pair| pair,
            else => return null,
        };
        return if (isWide(pair.a) or isWide(pair.b)) null else pair;
    }

    /// `volatile_load`: what `from` holds, read volatilely, written to `into` as any value is. As rustc does, a
    /// scalar is one access of its width and a pair one of each half; other values are copied in pieces of 8, 4, 2
    /// and 1 bytes, as LLVM copies the volatile `memcpy` rustc makes of them, each piece read once.
    fn volatileRead(b: *Body, into: Place, from: Place) codegen.Error!void {
        if (from.layout.size == 0) return;
        switch (from.layout.repr) {
            .scalar => |repr| if (!isWide(repr.scalar)) {
                const how, _ = try b.accessOf(repr.scalar);
                const v = b.vreg();
                try b.loadVolatile(v, how, from.addr.base.vreg, 0);
                return b.write(into, .{ .scalar = .{ .v = v, .kind = repr.scalar } });
            },
            else => {},
        }
        if (narrowPair(from.layout)) |pair| {
            const parts = [2]struct { schema.Scalar, u64 }{ .{ pair.a, 0 }, .{ pair.b, pair.b_offset } };
            var values: [2]VReg = undefined;
            for (parts, &values) |half, *v| {
                const how, _ = try b.accessOf(half[0]);
                v.* = b.vreg();
                try b.loadVolatile(v.*, how, from.addr.base.vreg, half[1]);
            }
            try b.storeScalar(.{ .v = values[0], .kind = pair.a }, into.addr, pair.a);
            return b.storeScalar(.{ .v = values[1], .kind = pair.b }, into.addr.offset(pair.b_offset), pair.b);
        }
        try b.volatileBytes(into.addr, from.addr, from.layout.size, .read);
    }

    /// `volatile_store`: `value` written volatilely to `into`, in the accesses `volatileRead` reads with.
    fn volatileWrite(b: *Body, into: Place, value: Read) codegen.Error!void {
        switch (value) {
            .nothing => if (into.layout.size != 0) return b.malformed("a value without a size is written to a place that has one", .{}),
            .scalar => |scalar| {
                const kind = switch (into.layout.repr) {
                    .scalar => |repr| repr.scalar,
                    else => return b.malformed("a scalar is written volatilely to a place that holds none", .{}),
                };
                if ((isFloat(scalar.kind) or isFloat(kind)) and !std.meta.eql(scalar.kind.primitive, kind.primitive)) {
                    return b.malformed("a value of one kind is written volatilely to a place of another", .{});
                }
                const how, _ = try b.accessOf(kind);
                try b.storeVolatile(how, into.addr.base.vreg, 0, scalar.v);
            },
            .memory => |from| {
                if (from.layout.size != into.layout.size) {
                    return b.malformed("a value of {d} bytes is written volatilely to a place of {d}", .{ from.layout.size, into.layout.size });
                }
                if (narrowPair(into.layout)) |pair| {
                    // Either half may be in a register (`held_pair`): each is read as any value is.
                    const first = try b.loadScalar(from.addr, pair.a);
                    const second = try b.loadScalar(from.addr.offset(pair.b_offset), pair.b);
                    const first_how, _ = try b.accessOf(pair.a);
                    const second_how, _ = try b.accessOf(pair.b);
                    try b.storeVolatile(first_how, into.addr.base.vreg, 0, first.v);
                    return b.storeVolatile(second_how, into.addr.base.vreg, pair.b_offset, second.v);
                }
                try b.volatileBytes(into.addr, from.addr, into.layout.size, .write);
            },
        }
    }

    /// Copies `size` bytes in pieces of 8, 4, 2 and 1 bytes, the reads (`.read`) or the writes (`.write`) volatile.
    /// Inline whatever the size: a call of `memcpy` would make no promise about its accesses.
    fn volatileBytes(b: *Body, into: Addr, from: Addr, size: u64, side: enum { read, write }) codegen.Error!void {
        const src_base, const src_disp = try b.based(from);
        const dst_base, const dst_disp = try b.based(into);
        var done: u64 = 0;
        for ([_]u64{ 8, 4, 2, 1 }) |bytes| {
            const how = Access.int(bytes, false).?;
            while (size - done >= bytes) : (done += bytes) {
                const v = b.vreg();
                const at: i64 = @intCast(done);
                if (side == .read) try b.loadVolatile(v, how, src_base, src_disp + at) else try b.load(v, how, src_base, src_disp + at);
                if (side == .write) try b.storeVolatile(how, dst_base, dst_disp + at, v) else try b.store(how, dst_base, dst_disp + at, v);
            }
        }
    }

    /// Calls a function of the platform's C library by name.
    fn callC(b: *Body, name: []const u8, args: []const VReg, ret: Ty) codegen.Error!VReg {
        _ = try b.u.named(name);
        return b.callNamed(name, args, ret);
    }

    fn callNamed(b: *Body, name: []const u8, args: []const VReg, ret: Ty) codegen.Error!VReg {
        const regs = try b.emitCall(.{ .name = name }, args, .{ .ret = ret });
        return regs[0];
    }

    /// What a call is made to: a symbol, or the address in a register.
    const Target = union(enum) { name: []const u8, address: VReg };

    const CallOptions = struct {
        ret: Ty = .i64,
        /// The type of a second result register (a pair).
        ret2: ?Ty = null,
        /// The address the callee writes a result it returns in memory to.
        sret: ?VReg = null,
        /// The landing pad of what the callee throws.
        pad: ?u32 = null,
        /// Only for verified named packed stack scalars; excludes sret and indirect target.
        arg_abi: []const ir.ArgAbi = &.{},
    };

    /// Emits a call and returns its result registers (two consecutive ones for a pair).
    fn emitCall(b: *Body, target: Target, args: []const VReg, o: CallOptions) codegen.Error![2]VReg {
        const first = b.vreg();
        const second = if (o.ret2 != null) b.vreg() else first;
        // zjit takes the address it calls and the address of a result in memory as the first arguments.
        const leading = @intFromBool(target == .address) + @as(usize, @intFromBool(o.sret != null));
        const all = try b.func.alloc().alloc(VReg, leading + args.len);
        var taken: usize = 0;
        if (target == .address) {
            all[taken] = target.address;
            taken += 1;
        }
        if (o.sret) |p| {
            all[taken] = p;
            taken += 1;
        }
        @memcpy(all[taken..], args);
        const metas = if (o.arg_abi.len != 0 and o.sret != null) metas: {
            const with_sret = try b.func.alloc().alloc(ir.ArgAbi, o.arg_abi.len + 1);
            with_sret[0] = .{};
            @memcpy(with_sret[1..], o.arg_abi);
            break :metas with_sret;
        } else o.arg_abi;
        try b.emit(.{
            .call = .{
                .dst = first,
                .dst2 = if (o.ret2 != null) second else ir.no_vreg,
                // Every call is to a symbol or through a register.
                .addr = 0,
                .args = all,
                .arg_abi = metas,
                .sym = switch (target) {
                    .name => |name| try b.symbolRef(name, false),
                    .address => ir.no_sym,
                },
                .indirect = target == .address,
                .sret = o.sret != null,
                .ret_ty = o.ret.asIr(),
                .ret2_ty = if (o.ret2) |t| t.asIr() else .i64,
                .unwind = if (o.pad) |p| Ref.of(.pad, p) else ir.no_block,
            },
        });
        return .{ first, second };
    }

    /// The landing pad of a call that may unwind, if anything is to be done when it does (`Function.callOrInvoke`).
    fn padFor(b: *Body, fn_abi: *const schema.FnAbi, unwind: schema.UnwindAction) codegen.Error!?u32 {
        const action: @FieldType(Pad, "action") = switch (b.unwindingOut(fn_abi, unwind)) {
            // Nothing is done when the callee unwinds: the unwind tables take it on to the caller.
            .@"continue", .@"unreachable" => return null,
            .cleanup => |cleanup| .{ .cleanup = cleanup.target },
            .terminate => |terminate| .{ .terminate = terminate.panic },
        };
        if (b.u.source.eh_personality == null) return b.unsupported("unwinding on a target without landing pads", .{});
        for (b.pads.items) |pad| if (std.meta.eql(pad.action, action)) return pad.label;
        const pad_label: u32 = @intCast(b.pads.items.len);
        try b.pads.append(b.u.arena, .{ .label = pad_label, .action = action });
        return pad_label;
    }

    /// What unwinding out of a callee of this ABI does. In a callee's body lowered in place, unwinding out of it is
    /// what unwinding out of the call of it did: that body has no cleanup of its own (`inlinable`).
    fn unwindingOut(b: *const Body, fn_abi: *const schema.FnAbi, unwind: schema.UnwindAction) schema.UnwindAction {
        const action = function.unwindOf(fn_abi, unwind);
        if (b.frame) |frame| if (action == .@"continue") return frame.unwind;
        return action;
    }

    /// The memory the landing pads of the function leave what they caught in.
    fn caughtSlot(b: *Body) codegen.Error!Addr {
        if (b.caught) |slot_addr| return slot_addr;
        const s = try b.slot(word, word);
        b.caught = s;
        return s;
    }

    /// Writes the landing pads (`Function.cleanupPad`, `Function.terminatePad`). A pad leaves the exception in memory
    /// and starts a block of its own: no register is live into it.
    fn lowerPads(b: *Body) codegen.Error!void {
        // A terminate pad calls a panic function, which adds no pad: the list does not grow under the loop.
        for (b.pads.items) |pad| {
            try b.startBlock(Ref.of(.pad, pad.label));
            const caught = b.vreg();
            switch (pad.action) {
                .cleanup => |target| {
                    try b.emit(.{ .landingpad = .{ .dst = caught } });
                    try b.storeScalar(.{ .v = caught, .kind = usize_kind }, try b.caughtSlot(), usize_kind);
                    try b.jump(target);
                },
                .caught => |caught_by| {
                    try b.emit(.{ .landingpad = .{ .dst = caught, .catch_all = true } });
                    const data = try b.loadScalar(caught_by.data, usize_kind);
                    const catch_fn = try b.loadScalar(caught_by.catch_fn, usize_kind);
                    _ = try b.emitCall(.{ .address = catch_fn.v }, &.{ data.v, caught }, .{});
                    try b.storeScalar(.{ .v = try b.constant(1), .kind = usize_kind }, caught_by.result, usize_kind);
                    try b.goTo(caught_by.done);
                },
                // Whatever is thrown, the program ends in the panic function rustc has for that.
                .terminate => |panic| {
                    try b.emit(.{ .landingpad = .{ .dst = caught, .catch_all = true } });
                    try b.callScalars(.{ .symbol = panic }, &.{}, .@"unreachable");
                    try b.deadEnd();
                },
            }
        }
    }

    /// Stops the program, where it is wrong to get to.
    fn trap(b: *Body) codegen.Error!void {
        _ = try b.callC("abort", &.{}, .i64);
        try b.deadEnd();
    }

    // ---- Types and ABIs -------------------------------------------------------------------------------------------

    fn laidOut(b: *const Body, id: schema.TypeId, comptime what: []const u8) codegen.Error!*const schema.Layout {
        const ty = b.u.typeOf(id);
        return b.u.layoutOf(ty.layout orelse return b.unsupported(what ++ " of `{f}`, a type without a layout", .{b.u.typeLabel(id)}));
    }

    fn sized(b: *const Body, id: schema.TypeId, comptime what: []const u8) codegen.Error!*const schema.Layout {
        const layout = try b.laidOut(id, what);
        if (function.unsized(layout)) return b.unsupported(what ++ " of the unsized type `{f}`", .{b.u.typeLabel(id)});
        return layout;
    }

    fn local(b: *Body, ty: schema.TypeId) codegen.Error!Place {
        const layout = try b.sized(ty, "a local");
        return .{ .addr = try b.slot(layout.size, layout.@"align"), .ty = ty, .layout = layout };
    }

    /// The place itself, or a frame slot with the value of a local kept in a register, for what reads it as bytes.
    fn asMemory(b: *Body, place: Place) codegen.Error!Place {
        if (place.addr.base != .held) return place;
        const memory = try b.local(place.ty);
        try b.write(memory, try b.readPlace(place));
        return memory;
    }

    /// A local kept in a register (`registerLocals`), of a type `heldKind` takes, or in two of a type `heldPair`
    /// takes.
    fn held(b: *Body, ty: schema.TypeId) codegen.Error!Place {
        const layout = try b.sized(ty, "a local");
        if (b.heldKind(ty)) |kind| return .{ .addr = .{ .base = .{ .held = .{ .v = b.vreg(), .kind = kind } } }, .ty = ty, .layout = layout };
        const pair = b.heldPair(ty) orelse return b.malformed("a local of `{f}` is kept in a register", .{b.u.typeLabel(ty)});
        return .{
            .addr = .{ .base = .{ .held_pair = .{
                .a = .{ .v = b.vreg(), .kind = pair.a },
                .b = .{ .v = b.vreg(), .kind = pair.b },
                .b_offset = pair.b_offset,
            } } },
            .ty = ty,
            .layout = layout,
        };
    }

    /// The scalar a value of this type is, if one register holds all of it: an integer of at most 64 bits, a
    /// boolean, a thin pointer or a float, with no bytes besides.
    fn heldKind(b: *const Body, ty: schema.TypeId) ?schema.Scalar {
        const layout = b.u.layoutOf(b.u.typeOf(ty).layout orelse return null);
        if (function.unsized(layout)) return null;
        const kind = switch (layout.repr) {
            .scalar => |repr| repr.scalar,
            else => return null,
        };
        return if (layout.size == registerBytes(kind)) kind else null;
    }

    /// The two scalars a value of this type is, if two registers hold them (`heldKind` of each half).
    fn heldPair(b: *const Body, ty: schema.TypeId) ?Passed.Pair {
        const layout = b.u.layoutOf(b.u.typeOf(ty).layout orelse return null);
        if (function.unsized(layout)) return null;
        const pair = switch (layout.repr) {
            .scalar_pair => |pair| pair,
            else => return null,
        };
        if (registerBytes(pair.a) == null or registerBytes(pair.b) == null) return null;
        return pair;
    }

    /// The bytes of a scalar one register holds, null for one it does not.
    fn registerBytes(kind: schema.Scalar) ?u64 {
        return switch (kind.primitive) {
            .bool => 1,
            .pointer => word,
            .int => |int| switch (int.bits) {
                8, 16, 32, 64 => int.bits / bits_per_byte,
                else => null,
            },
            .float => |float| switch (float.format) {
                .f32 => 4,
                .f64 => 8,
                else => null,
            },
        };
    }

    /// Which locals are kept in a register rather than a frame slot: those of a type `heldKind` takes that are
    /// written somewhere, whose address nothing takes, that no place reaches into but through the pointer they hold,
    /// and that no cleanup block names: a landing pad and what it runs have no register live into them
    /// (`ir.Func.checkPads`). A function that catches what unwinds goes on past its landing pad, and keeps none.
    fn registerLocals(b: *Body) codegen.Error![]const bool {
        const mir = b.mir;
        const arena = b.u.arena;
        const kept = try arena.alloc(bool, mir.locals.len);
        const written = try arena.alloc(bool, mir.locals.len);
        const pairs = try arena.alloc(bool, mir.locals.len);
        const mentions = try arena.alloc(u32, mir.locals.len);
        const second_reads = try arena.alloc(u32, mir.locals.len);
        for (mir.locals, kept, pairs) |declared, *keep, *pair| {
            pair.* = b.heldKind(declared.ty) == null and b.heldPair(declared.ty) != null;
            keep.* = pair.* or b.heldKind(declared.ty) != null;
        }
        @memset(written, false);
        @memset(mentions, 0);
        @memset(second_reads, 0);
        // The caller writes the arguments.
        @memset(written[1..][0..mir.arg_count], true);
        if (mir.spread_arg) |tuple| kept[tuple.index()] = false;
        var uses: Uses = .{ .kept = kept, .written = written, .pairs = pairs, .mentions = mentions, .second_reads = second_reads };
        for (mir.blocks) |*block| {
            uses.everything = block.cleanup;
            for (block.statements) |*statement| uses.statement(statement);
            uses.terminator(&block.terminator);
        }
        for (kept, written) |*keep, was| keep.* = keep.* and was and !uses.catches;
        b.mentions = mentions;
        b.second_reads = second_reads;
        return kept;
    }

    fn classify(b: *Body, arg: *const schema.ArgAbi) codegen.Error!Passed {
        return b.classifyMode(arg) catch |err| {
            if (err == error.CodegenFailed) b.refused_abi = arg;
            return err;
        };
    }

    fn classifyMode(b: *const Body, arg: *const schema.ArgAbi) codegen.Error!Passed {
        const layout = b.u.layoutOf(arg.layout);
        const name = b.u.typeLabel(arg.ty);
        switch (arg.mode) {
            .ignore => return .ignore,
            .direct => return switch (layout.repr) {
                .scalar => |repr| if (isWide(repr.scalar)) .wide else .{ .direct = repr.scalar },
                .vector => if (arg.mode.direct.attrs.ext == .none) vector: {
                    if (b.vectorShape(layout)) |v| break :vector .{ .vector = v };
                    break :vector b.unsupported("passing `{f}`, which is not a scalar, directly", .{name});
                } else b.unsupported("passing `{f}`, which is not a scalar, directly", .{name}),
                else => b.unsupported("passing `{f}`, which is not a scalar, directly", .{name}),
            },
            .pair => return switch (layout.repr) {
                .scalar_pair => |pair| .{ .pair = pair },
                else => b.malformed("`{f}` is passed as a pair of scalars and is not one", .{name}),
            },
            .cast => |cast| {
                const unit = cast.rest.unit;
                const uniform = cast.pad_i32_count == 0 and cast.rest_offset == null and cast.prefix.len == 0;
                if (uniform and unit.kind == .float and (unit.size == 4 or unit.size == 8) and cast.rest.total % unit.size == 0) {
                    const count = cast.rest.total / unit.size;
                    // Several are a homogeneous aggregate of AAPCS64; no other ABI here has them.
                    if (count == 1 or b.u.module.target.arch == .aarch64)
                        return .{ .cast = .{ .unit = unit.size, .count = count, .ty = if (unit.size == 4) .f32 else .f64 } };
                }
                const simple = uniform and unit.kind == .integer and unit.size >= 1 and unit.size <= word;
                if (!simple) return b.unsupported("passing `{f}` in registers of mixed kinds", .{name});
                if (!std.math.isPowerOfTwo(unit.size)) {
                    // An integer of 3, 5, 6 or 7 bytes (LLVM's `i24`, `i40`, ...), which is how the Rust ABI passes a
                    // small aggregate of that size, has a register of the next size up to itself: its caller leaves
                    // the bits past it undefined and its callee ignores them. `toCast` zeroes them and `fromCast`
                    // stores only the value. Several such units would lie `unit.size` bytes apart in memory, not a
                    // register apart; no ABI zrust targets makes them.
                    if (cast.rest.total != unit.size) {
                        return b.unsupported("passing `{f}` in several registers of {d} bytes", .{ name, unit.size });
                    }
                    return .{ .cast = .{ .unit = std.math.ceilPowerOfTwoAssert(u64, unit.size), .count = 1 } };
                }
                const count = std.math.divCeil(u64, cast.rest.total, unit.size) catch unreachable;
                return .{ .cast = .{ .unit = unit.size, .count = count } };
            },
            .indirect => |indirect| {
                if (indirect.address_space orelse 0 != 0) return b.unsupported("passing `{f}` in another address space", .{name});
                if (indirect.mode != .pointer) return b.unsupported("passing `{f}` on the stack", .{name});
                return .{ .indirect = indirect.attrs.pointee_align orelse layout.@"align" };
            },
            .indirect_unsized => return b.unsupported("passing `{f}`, which has no size known when compiling", .{name}),
        }
    }

    /// Exact Apple ARM64 typed Q or four independently tested opaque D/Q shapes.
    /// No arithmetic or other target/lane-count/layout enablement.
    fn vectorShape(b: *const Body, layout: *const schema.Layout) ?Vector {
        const target = b.u.module.target;
        if (target.arch != .aarch64 or target.format != .macho or (layout.size != 8 and layout.size != 16) or layout.@"align" != layout.size or layout.uninhabited) return null;
        const vector = switch (layout.repr) {
            .vector => |v| v,
            else => return null,
        };
        const ty: Ty, const shape: ?ir.VectorShape = switch (vector.element.primitive) {
            .int => |i| ints: {
                if (i.bits == 32 and vector.count == 4 and layout.size == 16) break :ints .{ .v4i32, null };
                if (i.bits == 64 and vector.count == 2 and layout.size == 16) break :ints .{ .v2i64, null };
                if (i.bits == 8 and vector.count == 8 and layout.size == 8) break :ints .{ .v2i64, .i8x8 };
                if (i.bits == 64 and vector.count == 1 and layout.size == 8) break :ints .{ .v2i64, .i64x1 };
                if (i.bits == 8 and vector.count == 16 and layout.size == 16) break :ints .{ .v2i64, .i8x16 };
                if (i.bits == 16 and vector.count == 8 and layout.size == 16) break :ints .{ .v2i64, .i16x8 };
                if (i.bits == 16 and vector.count == 4 and layout.size == 8) break :ints .{ .v2i64, .i16x4 };
                if (i.bits == 32 and vector.count == 2 and layout.size == 8) break :ints .{ .v2i64, .i32x2 };
                return null;
            },
            .float => |f| if (f.format == .f32 and vector.count == 4 and layout.size == 16) .{ .v4f32, null } else if (f.format == .f64 and vector.count == 2 and layout.size == 16) .{ .v2f64, null } else return null,
            else => return null,
        };
        if (vector.element.valid_range) |range| {
            const bits: u64 = switch (vector.element.primitive) {
                .int => |i| i.bits,
                .float => |f| switch (f.format) {
                    .f32 => 32,
                    .f64 => 64,
                    else => return null,
                },
                else => return null,
            };
            if (range.start != 0 or range.end != (@as(u128, 1) << @as(u7, @intCast(bits))) - 1) return null;
        }
        return .{ .ty = ty, .element = vector.element, .count = vector.count, .shape = shape };
    }

    fn vectorMatches(b: *const Body, place: Place, vector: Vector) bool {
        const actual = b.vectorShape(place.layout) orelse return false;
        return actual.ty == vector.ty and actual.count == vector.count and actual.shape == vector.shape and std.meta.eql(actual.element.primitive, vector.element.primitive);
    }

    fn markVector(b: *Body, v: VReg, shape: ?ir.VectorShape) codegen.Error!void {
        if (v < b.vector_shapes.items.len and b.vector_shapes.items[v] != null) {
            if (b.vector_shapes.items[v] != shape) return b.malformed("a virtual register changed its vector ABI shape", .{});
            return;
        }
        if (shape == null) return;
        if (v >= b.vector_shapes.items.len) {
            const old = b.vector_shapes.items.len;
            try b.vector_shapes.resize(b.func.alloc(), @as(usize, v) + 1);
            @memset(b.vector_shapes.items[old..], null);
        }
        b.vector_shapes.items[v] = shape;
    }

    fn loadVector(b: *Body, place: Place, vector: Vector) codegen.Error!VReg {
        if (!b.vectorMatches(place, vector)) return b.unsupported("a vector ABI value with a different lane layout", .{});
        const base, const disp = try b.based(place.addr);
        const v = b.vreg();
        try b.markVector(v, vector.shape);
        try b.load(v, .{ .ty = vector.ty.asIr() }, base, disp);
        return v;
    }

    fn storeVector(b: *Body, place: Place, vector: Vector, v: VReg) codegen.Error!void {
        if (!b.vectorMatches(place, vector)) return b.unsupported("a vector ABI value with a different lane layout", .{});
        const base, const disp = try b.based(place.addr);
        try b.markVector(v, vector.shape);
        try b.store(.{ .ty = vector.ty.asIr() }, base, disp, v);
    }

    /// A named fixed argument in one general-purpose register, using only the scalar widths
    /// exercised by this Darwin variadic-call slice. Avoid aggregates, FP registers and stack slots.
    fn fixedCRegister(b: *const Body, arg: *const schema.ArgAbi) bool {
        const layout = b.u.layoutOf(arg.layout);
        if (arg.mode != .direct or layout.repr != .scalar) return false;
        return switch (layout.repr.scalar.scalar.primitive) {
            .int => |int| (int.bits == 32 or int.bits == 64) and layout.size == int.bits / 8,
            .pointer => |ptr| ptr.address_space == 0 and layout.size == word,
            else => false,
        };
    }

    /// Direct Apple AArch64 C variadic calls of GP scalars only: named scalars fit in registers,
    /// promoted unnamed i32/u32/i64/u64/pointers each occupy one eight-byte stack slot. The
    /// ordinary all-integer object-code call can represent this placement by filling unused
    /// GP argument registers before the unnamed arguments. No definitions, indirect calls,
    /// named spills, FP, aggregates, wide or unpromoted arguments are selected.
    fn directDarwinVariadic(b: *const Body, fn_abi: *const schema.FnAbi) bool {
        if (!fn_abi.c_variadic or fn_abi.conv != .c or b.u.module.target.arch != .aarch64 or
            b.u.module.target.format != .macho or fn_abi.fixed_count > fn_abi.args.len or
            fn_abi.fixed_count > gp_arg_regs_aarch64) return false;
        const extra = fn_abi.args.len - fn_abi.fixed_count;
        if (extra != 0 and (fn_abi.fixed_count == 0 or extra > ir.max_args - gp_arg_regs_aarch64)) return false;
        if (fn_abi.ret.mode != .ignore and !b.fixedCRegister(&fn_abi.ret)) return false;
        for (fn_abi.args) |*arg| {
            if (!b.fixedCRegister(arg)) return false;
            if (extra != 0 and arg.mode.direct.attrs.ext != .none) return false;
        }
        return true;
    }

    /// Checks that zjit can make or take calls of this ABI.
    fn callable(b: *const Body, fn_abi: *const schema.FnAbi, defining: bool) codegen.Error!void {
        if (fn_abi.c_variadic) return b.unsupported("a C-variadic function", .{});
        switch (fn_abi.conv) {
            .c, .rust => {},
            // These callees keep more registers than C asks of them, so a call as to C is a correct call of them.
            // A definition would keep too few.
            .cold, .preserve_most, .preserve_all => if (defining) {
                return b.unsupported("defining a function of the `{s}` calling convention", .{@tagName(fn_abi.conv)});
            },
            else => return b.unsupported("the calling convention `{s}`", .{@tagName(fn_abi.conv)}),
        }
    }

    /// Apple ARM64 stack placement is now available for exact named direct
    /// scalars and casts (`castShape`). Leave all other targets and register-only
    /// signatures unchanged.
    fn stackMetas(b: *Body, tys: []const Ty, shapes: []const ArgShape, sret_apart: bool) codegen.Error![]const ir.ArgAbi {
        if (b.u.module.target.arch != .aarch64 or b.u.module.target.format != .macho) return &.{};
        var gp: usize = 0;
        var fp: usize = 0;
        var legacy_spill = false;
        var metas: ?[]ir.ArgAbi = null;
        for (tys, shapes, 0..) |t, shape, i| {
            // The hidden result pointer is x8, not an x0..x7 argument.
            if (sret_apart and i == 0) continue;
            const spilling = if (t == .i64) spill: {
                gp += 1;
                break :spill gp > gp_arg_regs_aarch64;
            } else spill: {
                fp += 1;
                break :spill fp > fp_arg_regs_aarch64;
            };
            if (!spilling) continue;
            legacy_spill = legacy_spill or !shape.stack_known;
            if (!shape.narrow) continue;
            if (!shape.stack_known or !shape.meta.narrow()) return b.unsupported("passing an integer narrower than 64 bits on the stack (unproven Apple ARM64 ABI shape)", .{});
            if (metas == null) {
                metas = try b.func.alloc().alloc(ir.ArgAbi, tys.len);
                @memset(metas.?, .{});
            }
            metas.?[i] = shape.meta;
        }
        if (metas != null and legacy_spill) return b.unsupported("mixing packed named stack arguments with an unproven cast layout", .{});
        return metas orelse &.{};
    }

    /// The exact natural size/alignment of a direct scalar, not the Rust value's
    /// outer type or a rounded integer register used for an aggregate cast.
    fn directShape(b: *const Body, arg: *const schema.ArgAbi, kind: schema.Scalar) ArgShape {
        const layout = b.u.layoutOf(arg.layout);
        const bytes, const meta = scalarShape(kind) orelse return .legacy(narrowInt(kind));
        if (layout.size != bytes or layout.@"align" != bytes) return .legacy(narrowInt(kind));
        return .{ .narrow = meta.narrow(), .meta = meta };
    }

    /// A cast to one integer register (LLVM's `i8` ... `i64`, or `i24`, `i48` for an aggregate of 3, 5, 6 or 7 bytes,
    /// how the Rust ABI passes one of at most 8 bytes): on the stack LLVM gives it the slot of that integer rounded up
    /// to a power of two, which is `unit`. The bits past the value are the caller's to leave undefined, so it is read
    /// zero-extended and `fromCast` keeps only the value. Several units are an array, which `castPadding` keeps whole: on
    /// the stack words and floats lie one after another at their own alignment, narrower integers are unproven.
    fn castShape(cast: Cast) ArgShape {
        if (cast.ty != .i64) return .{};
        if (cast.count != 1) return if (cast.unit == word) .{} else .legacy(true);
        const width: ir.Width = switch (cast.unit) {
            1 => .w8,
            2 => .w16,
            4 => .w32,
            8 => .w64,
            else => unreachable,
        };
        return .{ .narrow = width != .w64, .meta = .{ .width = width } };
    }

    /// How many registers are left unused before a cast to several of them, after `gp_before` integer registers and the
    /// arguments of `tys`. AAPCS64 passes such a value whole: one that does not fit the registers of its kind goes on
    /// the stack and takes the ones left over with it. zjit would split it between the two.
    fn castPadding(b: *const Body, gp_before: usize, tys: []const Ty, cast: Cast) codegen.Error!usize {
        if (cast.count == 1 or b.u.module.target.arch != .aarch64) return 0;
        const gp = gpCount(tys);
        const left = if (cast.ty == .i64) gp_arg_regs_aarch64 -| (gp_before + gp) else fp_arg_regs_aarch64 -| (tys.len - gp);
        if (left >= cast.count) return 0;
        // AAPCS64 rounds the size of the aggregate up to a word there, which zjit would do to each float.
        if (cast.ty == .f32 and !b.appleArm64()) return b.unsupported("passing a struct of several `f32` on the stack", .{});
        return left;
    }

    /// A half of a scalar pair: rustc passes it as an argument of its own scalar type, so on the stack it takes that
    /// type's natural size and alignment, as a direct scalar does.
    fn pairHalfShape(kind: schema.Scalar) ArgShape {
        _, const meta = scalarShape(kind) orelse return .legacy(narrowInt(kind));
        return .{ .narrow = meta.narrow(), .meta = meta };
    }

    /// The natural size of a scalar and how a stack argument of it is read; null for one without a proven shape.
    fn scalarShape(kind: schema.Scalar) ?struct { u64, ir.ArgAbi } {
        return switch (kind.primitive) {
            .bool => .{ 1, .{ .width = .w8 } },
            .int => |int| switch (int.bits) {
                8 => .{ 1, .{ .width = .w8, .signed = int.signed } },
                16 => .{ 2, .{ .width = .w16, .signed = int.signed } },
                32 => .{ 4, .{ .width = .w32, .signed = int.signed } },
                64 => .{ 8, .{} },
                else => null,
            },
            .pointer => |ptr| if (ptr.address_space == 0) .{ word, .{} } else null,
            .float => |float| switch (float.format) {
                .f32 => .{ 4, .{} },
                .f64 => .{ 8, .{} },
                else => null,
            },
        };
    }

    /// Whether a scalar is a 128-bit integer, which lives in memory as two halves.
    fn isWide(kind: schema.Scalar) bool {
        return kind.primitive == .int and kind.primitive.int.bits == wide_bits;
    }

    /// Whether a scalar pair of the Rust ABI has a 128-bit integer for a half (`signal-hook-registry`'s `(u128, i32)`
    /// `SigId`, `Option<i128>`, `(u128, u128)`). rustc makes two values of a pair and LLVM passes each as an argument
    /// of its own: a 128-bit half in the next two integer registers, the other half in one, in order. On Apple's
    /// AArch64 and on Linux x86-64 no register is skipped to align the wide half, as `tests/support/wide-pair-abi.sh`
    /// checks against stock rustc; other targets would skip one on AAPCS64 and are not selected. Such a pair is
    /// returned in memory (it is more than two registers), so this is only ever an argument.
    fn wideRustPairArg(b: *const Body, pair: Passed.Pair, conv: schema.CallConv) bool {
        const target = b.u.module.target;
        if (conv != .rust or !((target.arch == .aarch64 and target.format == .macho) or
            (target.arch == .x86_64 and target.format == .elf))) return false;
        return isWide(pair.a) or isWide(pair.b);
    }

    /// Refuses a wide pair passed after `gp` integer registers that does not fit the argument registers, or with a
    /// float half, where nothing here has checked what LLVM does with it: anywhere but on Apple's AArch64.
    fn wideRustPairFits(b: *const Body, pair: Passed.Pair, gp: usize) codegen.Error!void {
        if (b.appleArm64()) return;
        if (isFloat(pair.a) or isFloat(pair.b)) return b.unsupported("passing a pair of a 128-bit integer and a float", .{});
        if (gp + wideHalfRegs(pair.a) + wideHalfRegs(pair.b) > b.gpArgRegs()) return b.unsupported("passing a wide scalar pair on the stack", .{});
    }

    /// The integer registers a half of a wide pair takes.
    fn wideHalfRegs(half: schema.Scalar) usize {
        return if (isWide(half)) 2 else 1;
    }

    fn appleArm64(b: *const Body) bool {
        return b.u.module.target.arch == .aarch64 and b.u.module.target.format == .macho;
    }

    fn gpArgRegs(b: *const Body) usize {
        return if (b.u.module.target.arch == .aarch64) gp_arg_regs_aarch64 else gp_arg_regs_x86_64;
    }

    /// Whether a 128-bit integer passed after `gp` integer registers first takes a register to align it, null if it
    /// does not fit the registers. AAPCS64 passes it in an even-numbered pair, but Apple's AArch64 does not, and takes
    /// the next two registers whatever their numbers.
    fn wideNeedsPadding(b: *const Body, gp: usize) ?bool {
        const pad = b.u.module.target.arch == .aarch64 and !b.appleArm64() and gp % 2 == 1;
        return if (gp + @intFromBool(pad) + 2 > b.gpArgRegs()) null else pad;
    }

    /// How many words that mean nothing are passed before a 128-bit integer, after `gp_before` integer registers and
    /// the arguments of `tys`. One that does not fit the registers goes on the stack whole, aligned to its 16 bytes.
    /// zjit passes it as two words and would split it or align it to 8, so on Apple's AArch64 one word takes the
    /// register left over, as the ABI leaves it unused, and another the gap (`tests/support/wide-pair-abi.sh`).
    fn widePadding(b: *const Body, gp_before: usize, tys: []const Ty, shapes: []const ArgShape) codegen.Error!usize {
        const gp = gp_before + gpCount(tys);
        if (b.wideNeedsPadding(gp)) |pad| return @intFromBool(pad);
        if (!b.appleArm64()) return b.unsupported("passing a 128-bit integer on the stack", .{});
        const end = std.mem.alignForward(u64, try b.appleStackEnd(tys, shapes), word);
        return (gp_arg_regs_aarch64 -| gp) + @intFromBool(end % (2 * word) != 0);
    }

    /// Where the stack arguments of `tys` end on Apple's AArch64, which is zjit's own placement of them
    /// (`placeImpl` of its `abi.zig`, which it does not export).
    fn appleStackEnd(b: *const Body, tys: []const Ty, shapes: []const ArgShape) codegen.Error!u64 {
        var gp: usize = 0;
        var fp: usize = 0;
        var end: u64 = 0;
        for (tys, shapes) |t, shape| {
            const taken = if (t == .i64) &gp else &fp;
            const regs: usize = if (t == .i64) gp_arg_regs_aarch64 else fp_arg_regs_aarch64;
            if (taken.* < regs) {
                taken.* += 1;
                continue;
            }
            // Its size is that of its shape, which a call does not keep.
            if (t.isVector()) return b.unsupported("passing a 128-bit integer on the stack after a vector", .{});
            const size: u64 = if (shape.meta.narrow()) shape.meta.width.bytes() else t.asIr().size();
            end = std.mem.alignForward(u64, end, size) + size;
        }
        return end;
    }

    fn gpCount(tys: []const Ty) usize {
        var n: usize = 0;
        for (tys) |t| n += @intFromBool(t == .i64);
        return n;
    }

    /// Whether a scalar is an integer narrower than a register.
    fn narrowInt(kind: schema.Scalar) bool {
        return switch (kind.primitive) {
            .bool => true,
            .int => |int| int.bits < 64,
            .pointer, .float => false,
        };
    }

    // ---- The body -------------------------------------------------------------------------------------------------

    fn param(b: *Body, ty: Ty) codegen.Error!VReg {
        return b.paramOf(ty, .{});
    }

    fn paramOf(b: *Body, ty: Ty, shape: ArgShape) codegen.Error!VReg {
        try b.params.append(b.u.arena, ty);
        try b.param_shapes.append(b.u.arena, shape);
        return b.vreg();
    }

    /// The two registers of a 128-bit integer parameter, after what is passed to align it; returns the first.
    /// `apart` parameters before the rest are outside the argument registers.
    fn wideParam(b: *Body, apart: usize) codegen.Error!VReg {
        for (0..try b.widePadding(0, b.params.items[apart..], b.param_shapes.items[apart..])) |_| _ = try b.param(.i64);
        const first = try b.param(.i64);
        _ = try b.param(.i64);
        return first;
    }

    fn lowerBody(b: *Body) codegen.Error!void {
        const u = b.u;
        const mir = b.mir;
        try b.callable(b.fn_abi, true);
        const args = mir.locals[1..][0..mir.arg_count];
        const taken_apart: []const schema.TypeId = if (mir.spread_arg) |last| fields: {
            if (args.len == 0 or last.index() != args.len) {
                return b.malformed("the argument a caller passes field by field is not the last one", .{});
            }
            const ty = u.typeOf(args[args.len - 1].ty);
            break :fields switch (ty.kind) {
                .tuple => |tuple| tuple.fields,
                else => return b.malformed("`{f}` is passed field by field and is not a tuple", .{u.typeLabel(args[args.len - 1].ty)}),
            };
        } else &.{};
        const whole = args.len - @intFromBool(mir.spread_arg != null);
        if (b.fn_abi.args.len != whole + taken_apart.len + @intFromBool(b.track_caller)) {
            return b.unsupported("a function whose ABI has arguments the body does not name", .{});
        }

        // The parameters first: their registers are v0, v1, ... in the order the ABI passes them.
        b.ret = try b.classify(&b.fn_abi.ret);
        switch (b.ret) {
            // `sret`: x8 on AArch64, the first argument register on x86-64.
            .indirect => b.ret_pointer = try b.param(.i64),
            .pair => |pair| {
                b.ret_ty = try b.tyOf(pair.a);
                b.ret_ty2 = try b.tyOf(pair.b);
            },
            .cast => |cast| {
                b.ret_ty = cast.ty;
                b.ret_ty2 = try b.secondOfCast(cast);
            },
            .direct => |kind| b.ret_ty = try b.tyOf(kind),
            .vector => |v| {
                b.ret_ty = v.ty;
                b.func.ret_shape = v.shape;
            },
            .wide => b.ret_ty2 = .i64,
            .ignore => {},
        }
        // `second` is the register of the second half of a pair.
        const Incoming = struct { arg: *const schema.ArgAbi, passed: Passed, first: VReg, second: VReg };
        // The result pointer of AArch64 is in x8, outside the argument registers.
        const apart = @intFromBool(b.ret_pointer != null and u.module.target.arch == .aarch64);
        const incoming = try u.arena.alloc(Incoming, b.fn_abi.args.len);
        for (b.fn_abi.args, incoming) |*arg, *in| {
            const passed = try b.classify(arg);
            in.* = .{ .arg = arg, .passed = passed, .first = b.next, .second = b.next };
            switch (passed) {
                .ignore => {},
                .direct => |kind| _ = try b.paramOf(try b.tyOf(kind), b.directShape(arg, kind)),
                .vector => |v| try b.markVector(try b.param(v.ty), v.shape),
                .pair => |pair| {
                    const wide = b.wideRustPairArg(pair, b.fn_abi.conv);
                    if (wide) try b.wideRustPairFits(pair, gpCount(b.params.items[apart..]));
                    for ([2]schema.Scalar{ pair.a, pair.b }, [2]*VReg{ &in.first, &in.second }) |half, at| {
                        at.* = if (wide and isWide(half)) try b.wideParam(apart) else try b.paramOf(try b.tyOf(half), pairHalfShape(half));
                    }
                },
                .cast => |cast| {
                    for (0..try b.castPadding(0, b.params.items[apart..], cast)) |_| _ = try b.param(cast.ty);
                    in.first = b.next;
                    for (0..cast.count) |_| _ = try b.paramOf(cast.ty, castShape(cast));
                },
                .indirect => _ = try b.param(.i64),
                .wide => in.first = try b.wideParam(apart),
            }
        }
        const vector_signature = b.ret_ty.isVector() or for (b.params.items) |t| {
            if (t.isVector()) break true;
        } else false;
        if (vector_signature) {
            if (b.fn_abi.conv != .rust and b.fn_abi.conv != .c) return b.unsupported("a vector ABI signature of a calling convention other than C and Rust", .{});
            b.func.vector_abi = true;
        }
        b.func.param_abi = try b.stackMetas(b.params.items, b.param_shapes.items, b.ret_pointer != null);

        b.cur = try b.func.addBlock(entry_name);
        // After the parameters, which are the first registers.
        if (b.ret_pointer) |p| {
            b.ret_pointer_slot = try b.slot(word, word);
            const base, const disp = try b.based(b.ret_pointer_slot.?);
            try b.store(.word, base, disp, p);
        }
        const locals = try u.arena.alloc(Place, mir.locals.len);
        const in_registers = try b.registerLocals();
        // The result returned in memory is where the pointer in `ret_pointer_slot` points; each block loads it.
        locals[0] = if (b.ret_pointer_slot != null) .{
            .addr = .{ .base = .{ .vreg = undefined } },
            .ty = mir.locals[0].ty,
            .layout = try b.sized(mir.locals[0].ty, "a result"),
        } else if (in_registers[0] and b.ret == .direct) try b.held(mir.locals[0].ty) else try b.local(mir.locals[0].ty);
        for (incoming[0..whole], args[0..whole], locals[1..][0..whole], in_registers[1..][0..whole]) |in, declared, *place, keep| {
            place.* = try b.argument(in.arg, in.passed, in.first, in.second, declared.ty, keep);
        }
        if (mir.spread_arg != null) {
            const tuple = try b.local(args[whole].ty);
            for (incoming[whole..][0..taken_apart.len], taken_apart, 0..) |in, field, index| {
                const passed = try b.argument(in.arg, in.passed, in.first, in.second, field, false);
                try b.write(try b.fieldOf(tuple, @intCast(index), field), try b.readPlace(passed));
            }
            locals[1 + whole] = tuple;
        }
        if (b.track_caller) {
            const in = incoming[whole + taken_apart.len];
            if (in.passed != .direct or in.passed.direct.primitive != .pointer) {
                return b.malformed("the location of a caller is not passed as a pointer", .{});
            }
            // Kept in a slot: a register would have to live through the whole function.
            const location = try b.slot(word, word);
            const base, const disp = try b.based(location);
            try b.store(.word, base, disp, in.first);
            b.location_slot = location;
        }
        for (mir.locals[1 + args.len ..], locals[1 + args.len ..], in_registers[1 + args.len ..]) |declared, *place, keep| {
            place.* = if (keep) try b.held(declared.ty) else try b.local(declared.ty);
        }
        b.locals = locals;
        try b.goTo(Ref.of(.block, 0));

        const live = try b.reachable();
        for (mir.blocks, live, 0..) |*block, is_live, index| {
            try b.startBlock(Ref.of(.block, index));
            if (!is_live) {
                try b.goTo(Ref.of(.block, index));
                continue;
            }
            if (b.ret_pointer_slot) |kept| {
                const base, const disp = try b.based(kept);
                const p = b.vreg();
                try b.load(p, .word, base, disp);
                b.ret_pointer = p;
                b.locals[0].addr = .{ .base = .{ .vreg = p } };
            }
            // Every block starts without a line: the one written before it need not be the one that runs before.
            b.lines.block();
            b.fused = null;
            const fuse = b.fusible(block);
            for (block.statements, 0..) |*statement, statement_index| {
                b.at = .{ .block = index, .statement = statement_index };
                b.current = .{ .statement = statement };
                b.locate(statement.span, statement.scope) catch |err| {
                    try b.keepGoing(err);
                    continue;
                };
                b.fusing = fuse and statement_index + 1 == block.statements.len;
                b.lowerStatement(statement) catch |err| try b.keepGoing(err);
                b.fusing = false;
            }
            b.at = .{ .block = index, .statement = block.statements.len };
            b.current = .{ .terminator = &block.terminator };
            if (b.locate(block.terminator.span, block.terminator.scope)) |_| {
                b.lowerTerminator(&block.terminator) catch |err| try b.keepGoing(err);
            } else |err| try b.keepGoing(err);
        }
        b.at = null;
        b.current = .none;
        b.lowerPads() catch |err| try b.keepGoing(err);
    }

    /// Whether the last statement of a block may leave its comparison to the terminator (`fused`) rather than make it
    /// a boolean: it assigns a comparison of integers to a local that only the `switchInt` or `assert` after it reads,
    /// or a checked operator's result to a pair kept in registers whose overflow flag only the `assert` after it reads.
    /// The terminator then branches on the comparison itself, and the flag is never stored.
    fn fusible(b: *const Body, block: *const schema.Block) bool {
        if (block.statements.len == 0) return false;
        const assign = switch (block.statements[block.statements.len - 1].kind) {
            .assign => |*assign| assign,
            else => return false,
        };
        if (assign.place.projection.len != 0) return false;
        const assigned = assign.place.local.index();
        const branched_on: *const schema.Operand = switch (block.terminator.kind) {
            .switch_int => |*switch_int| on: {
                if (switch_int.branches.len != 1 or switch_int.branches[0].value > 1) return false;
                if (function.decided(b.u.source, block) != null) return false;
                break :on &switch_int.discr;
            },
            .assert => |*assert| if (function.checked(b.u.source, assert)) &assert.cond else return false,
            else => return false,
        };
        const place = switch (branched_on.*) {
            .copy, .move => |*place| place,
            .constant, .runtime_checks => return false,
        };
        if (place.local.index() != assigned) return false;
        return switch (assign.rvalue) {
            .binary_op => |op| condOf(op.op, false) != null and place.projection.len == 0 and b.mentions[assigned] == 2,
            .checked_binary_op => b.locals[assigned].addr.base == .held_pair and place.projection.len == 1 and
                place.projection[0] == .field and place.projection[0].field.index == 1 and b.second_reads[assigned] == 1,
            else => false,
        };
    }

    /// Says which line and column of the source the instructions that follow come from, where the module has debug
    /// info. zjit's line tables have no frames for inlined calls: code that MIR inlined is where the outermost call
    /// that brought it in is, the place of the frame it runs in.
    fn locate(b: *Body, written: schema.SpanId, scope: ?schema.ScopeId) codegen.Error!void {
        if (b.u.source.debug == null) return;
        // A callee's body lowered in place is at its call, as one that MIR inlined is (`lowerInlined`).
        if (b.frame != null) return;
        var id = written;
        var at = scope;
        while (at) |current| : (at = b.mir.scopes[current.index()].parent) {
            if (b.mir.scopes[current.index()].inlined) |inlined| id = inlined.call_site;
        }
        const span = &b.u.source.spans[id.index()];
        // Line 0 is no line of any file.
        if (span.start_line == zjit.no_line) return;
        b.lines.statement(.{ .file = span.file, .line = span.start_line, .column = span.start_col });
    }

    /// Says the position of the statement being lowered before its first instruction, unless the instructions before
    /// are at the same position. A `loc` with no instruction after it, or the same position as the one before, would
    /// only add a row to the line table that no address is found at.
    fn flushLoc(b: *Body) codegen.Error!void {
        const position = b.lines.take() orelse return;
        const path = try b.u.sourcePath(position.file);
        // A position before the first block was no IR.
        const block = b.cur orelse return b.reject(error.Syntax);
        try b.func.addLoc(block, path, position.line, position.column);
    }

    /// The memory of an argument, with the value the caller passed in it; a register instead if it is to be `kept`
    /// there and comes in one of the same kind.
    fn argument(b: *Body, arg: *const schema.ArgAbi, passed: Passed, first: VReg, second: VReg, ty: schema.TypeId, kept: bool) codegen.Error!Place {
        const layout = try b.sized(ty, "an argument");
        if (b.u.layoutOf(arg.layout).size != layout.size) return b.malformed("`{f}` is passed as a value of another size", .{b.u.typeLabel(ty)});
        const in_register = kept and passed == .direct and if (b.heldKind(ty)) |kind| std.meta.eql(kind.primitive, passed.direct.primitive) else false;
        const place = if (in_register) try b.held(ty) else try b.local(ty);
        switch (passed) {
            .ignore => {},
            .direct => |kind| try b.storeScalar(.{ .v = first, .kind = kind }, place.addr, kind),
            .vector => |v| try b.storeVector(place, v, first),
            .wide => try b.storeHalves(place.addr, .{ first, first + 1 }),
            .pair => |pair| {
                if (b.wideRustPairArg(pair, b.fn_abi.conv)) {
                    try b.storeWideHalf(first, pair.a, place.addr);
                    try b.storeWideHalf(second, pair.b, place.addr.offset(pair.b_offset));
                } else try b.storePair(place.addr, pair, .{ .v = first, .kind = pair.a }, .{ .v = second, .kind = pair.b });
            },
            .cast => |cast| try b.fromCast(first, cast, place.addr, layout.size),
            // The caller made this memory for the call. It is copied into a slot all the same: the register would
            // have to live through the whole function.
            .indirect => try b.copyBytes(place.addr, .{ .base = .{ .vreg = first } }, layout.size),
        }
        return place;
    }

    /// Stores a half of a wide pair from its registers, the first of them `first`.
    fn storeWideHalf(b: *Body, first: VReg, half: schema.Scalar, into: Addr) codegen.Error!void {
        if (isWide(half)) return b.storeHalves(into, .{ first, first + 1 });
        try b.storeScalar(.{ .v = first, .kind = half }, into, half);
    }

    /// Stores the registers of a `cast` pass mode into a value of `size` bytes.
    fn fromCast(b: *Body, first: VReg, cast: Cast, into: Addr, size: u64) codegen.Error!void {
        const total = cast.unit * cast.count;
        const scratch = try b.slot(total, word);
        const base, const disp = try b.based(scratch);
        const how = try b.accessOfUnit(cast);
        for (0..cast.count) |k| {
            try b.store(how, base, disp + @as(i64, @intCast(k * cast.unit)), first + @as(VReg, @intCast(k)));
        }
        try b.copyBytes(into, scratch, @min(size, total));
    }

    /// Loads a value of `size` bytes into the registers of a `cast` pass mode.
    fn toCast(b: *Body, from: Addr, cast: Cast, size: u64) codegen.Error![]VReg {
        const total = cast.unit * cast.count;
        const how = try b.accessOfUnit(cast);
        const scratch = try b.slot(total, word);
        // The registers may be larger than the value: what is past its end must not be read from it.
        if (size < total) {
            const zero = try b.constant(0);
            const base, const disp = try b.based(scratch);
            var done: u64 = 0;
            while (done < total) : (done += cast.unit) try b.store(how, base, disp + @as(i64, @intCast(done)), zero);
        }
        try b.copyBytes(scratch, from, @min(size, total));
        const regs = try b.u.arena.alloc(VReg, cast.count);
        const base, const disp = try b.based(scratch);
        for (regs, 0..) |*reg, k| {
            reg.* = b.vreg();
            try b.load(reg.*, how, base, disp + @as(i64, @intCast(k * cast.unit)));
        }
        return regs;
    }

    /// How a register of a `cast` pass mode is loaded and stored: the bytes of the value, not extended.
    fn accessOfUnit(b: *const Body, cast: Cast) codegen.Error!Access {
        if (cast.ty != .i64) return .{ .ty = cast.ty.asIr() };
        return Access.int(cast.unit, false) orelse b.malformed("an integer register of {d} bytes", .{cast.unit});
    }

    /// The type of the second register a value of a `cast` pass mode is returned in, null if it is in one.
    fn secondOfCast(b: *const Body, cast: Cast) codegen.Error!?Ty {
        return switch (cast.count) {
            1 => null,
            2 => cast.ty,
            else => b.unsupported("a value returned in {d} registers", .{cast.count}),
        };
    }

    /// The blocks a run of the function can get to (`Function.reachable`), cleanup blocks through the calls that unwind
    /// into them.
    fn reachable(b: *Body) codegen.Error![]const bool {
        const u = b.u;
        const blocks = b.mir.blocks;
        const live = try u.arena.alloc(bool, blocks.len);
        @memset(live, false);
        var pending: std.ArrayList(usize) = .empty;
        live[0] = true;
        try pending.append(u.arena, 0);
        while (pending.pop()) |index| {
            var next: std.ArrayList(schema.BlockId) = .empty;
            b.at = .{ .block = index, .statement = blocks[index].statements.len };
            switch (blocks[index].terminator.kind) {
                .goto => |goto| try next.append(u.arena, goto.target),
                .switch_int => |*switch_int| if (function.decided(u.source, &blocks[index])) |only| {
                    try next.append(u.arena, only);
                } else {
                    for (switch_int.branches) |branch| try next.append(u.arena, branch.target);
                    try next.append(u.arena, switch_int.otherwise);
                },
                .drop => |*drop| {
                    try next.append(u.arena, drop.target);
                    const glue: ?*const schema.FnAbi = switch (drop.glue) {
                        .none => null,
                        .direct => |direct| try u.abiOf(direct.symbol),
                        .virtual => |virtual| &u.source.fn_abis[virtual.abi.index()],
                    };
                    if (glue) |fn_abi| try unwindsInto(&next, u.arena, fn_abi, drop.unwind);
                },
                .call => |*call| {
                    if (call.target) |target| try next.append(u.arena, target);
                    if (function.calledThrough(u.source, call)) |fn_abi| try unwindsInto(&next, u.arena, fn_abi, call.unwind);
                },
                .assert => |*assert| {
                    try next.append(u.arena, assert.target);
                    if (function.checked(u.source, assert)) try unwindsInto(&next, u.arena, try u.abiOf(assert.panic), assert.unwind);
                },
                .inline_asm => |inline_asm| if (inline_asm.destination) |target| try next.append(u.arena, target),
                .@"resume", .abort, .@"return", .@"unreachable" => {},
            }
            for (next.items) |target| {
                if (live[target.index()]) continue;
                live[target.index()] = true;
                try pending.append(u.arena, target.index());
            }
        }
        b.at = null;
        return live;
    }

    /// Appends the cleanup block a callee of this ABI unwinds into, if it has one (`function.unwindsInto`).
    fn unwindsInto(next: *std.ArrayList(schema.BlockId), arena: std.mem.Allocator, fn_abi: *const schema.FnAbi, unwind: schema.UnwindAction) error{OutOfMemory}!void {
        switch (function.unwindOf(fn_abi, unwind)) {
            .cleanup => |cleanup| try next.append(arena, cleanup.target),
            .@"continue", .@"unreachable", .terminate => {},
        }
    }

    // ---- Statements -----------------------------------------------------------------------------------------------

    fn lowerStatement(b: *Body, statement: *const schema.Statement) codegen.Error!void {
        switch (statement.kind) {
            .assign => |*assign| try b.lowerAssign(&assign.place, &assign.rvalue),
            .storage_live, .storage_dead => {},
            // A promise for an optimizer; there is none.
            .assume => {},
            .copy_nonoverlapping => |*copy| {
                const from = try b.typed(&copy.src);
                const src = try b.scalarIn(from.read, .pointer);
                const dst = try b.scalarOf(&copy.dst, .pointer);
                const count = try b.scalarOf(&copy.count, .int);
                const element = try b.sized(try b.pointeeOf(from.ty), "a copy of values");
                const size = try b.arithImm(.mul, count.v, @intCast(element.size));
                _ = try b.callC("memcpy", &.{ dst.v, src.v, size }, .i64);
            },
            .set_discriminant => |*set| try b.setDiscriminant(try b.variantOf(try b.placeOf(&set.place), set.variant)),
        }
    }

    fn lowerAssign(b: *Body, place: *const schema.Place, assigned: *const schema.Rvalue) codegen.Error!void {
        const into = try b.placeOf(place);
        const value: Value = switch (assigned.*) {
            .use => |*operand| return b.write(into, try b.read(operand)),
            .copy_for_deref => |*source| return b.write(into, try b.readPlace(try b.placeOf(source))),
            .reborrow => |*reborrow| return b.lowerTransmute(into, try b.readPlace(try b.placeOf(&reborrow.place))),
            .aggregate => |*aggregate| return b.lowerAggregate(into, aggregate),
            .repeat => |*repeat| return b.lowerRepeat(into, &repeat.operand, repeat.count),
            .ref => |*ref| return b.pointerTo(into, &ref.place),
            .address_of => |*raw| return b.pointerTo(into, &raw.place),
            .binary_op => |*op| switch (op.op) {
                .offset => moved: {
                    const p = try b.typed(&op.left);
                    const target = try b.sized(try b.pointeeOf(p.ty), "a pointer offset between values");
                    const count = try b.scalarOf(&op.right, .int);
                    const bytes = try b.arithImm(.mul, count.v, @intCast(target.size));
                    const base = try b.scalarIn(p.read, .pointer);
                    break :moved .{ .v = try b.arith(.add, base.v, bytes), .kind = base.kind };
                },
                .cmp => ordered: {
                    const left = try b.read(&op.left);
                    const right = try b.read(&op.right);
                    if (try b.wideIn(left)) |x| {
                        const y = try b.wideIn(right) orelse return b.malformed("a 128-bit integer compared with another type", .{});
                        break :ordered try b.wideThreeWay(x, y, try b.scalarAt(into, "an ordering"));
                    }
                    break :ordered try b.threeWay(try b.scalarIn(left, null), try b.scalarIn(right, null), try b.scalarAt(into, "an ordering"));
                },
                else => operated: {
                    const left = try b.read(&op.left);
                    if (try b.wideIn(left)) |x| return b.wideBinary(op.op, x, try b.read(&op.right), into);
                    if (left == .memory) {
                        if (op.op != .eq and op.op != .ne) return b.unsupported("the operator `{s}` on wide pointers", .{@tagName(op.op)});
                        break :operated .{ .v = try b.widePointersEqual(op.op, left, try b.read(&op.right)), .kind = boolean };
                    }
                    const x = try b.scalarIn(left, null);
                    const right = try b.read(&op.right);
                    // Only a shift takes an operand of another type than its left one, and of an amount of 128 bits it
                    // looks at the low bits alone.
                    const y: Value = if (try b.wideIn(right)) |amount|
                        .{ .v = amount.halves[0], .kind = usize_kind }
                    else
                        try b.scalarIn(right, null);
                    // The `switchInt` or `assert` that ends the block is the only reader of the boolean.
                    if (b.fusing and !isFloat(x.kind)) if (condOf(op.op, (try b.intInfo(x.kind)).signed)) |cond| {
                        b.fused = .{ .cond = cond, .x = x.v, .y = y.v };
                        return;
                    };
                    break :operated try b.binary(op.op, x, y, into);
                },
            },
            .checked_binary_op => |*op| {
                const pair = switch (into.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return b.malformed("a checked operator assigns to a place that is not a pair of scalars", .{}),
                };
                if (isWide(pair.a)) {
                    const left = try b.wideOperand(&op.left) orelse return b.malformed("a checked 128-bit operator on another type", .{});
                    const right = try b.wideOperand(&op.right) orelse return b.malformed("a checked 128-bit operator on another type", .{});
                    const overflowed = try b.wideChecked(op.op, left, right, into.addr);
                    return b.storeScalar(.{ .v = overflowed, .kind = boolean }, into.addr.offset(pair.b_offset), pair.b);
                }
                const result, const overflowed = try b.checkedOp(op.op, try b.scalarOf(&op.left, .int), try b.scalarOf(&op.right, .int));
                try b.storeScalar(result, into.addr, pair.a);
                // The `assert` that ends the block is the only reader of the flag: it branches on the condition.
                if (b.fusing) {
                    b.fused = overflowed;
                    return;
                }
                return b.storeScalar(.{ .v = try b.condition(overflowed), .kind = boolean }, into.addr.offset(pair.b_offset), pair.b);
            },
            .unary_op => |*op| switch (op.op) {
                .ptr_metadata => return b.lowerMetadata(into, &op.operand),
                else => unary: {
                    const read_operand = try b.read(&op.operand);
                    const operand = try b.wideIn(read_operand) orelse break :unary try b.unary(op.op, try b.scalarIn(read_operand, null));
                    const lo, const hi = operand.halves;
                    const minus_one = try b.constant(-1);
                    if (op.op == .not) return b.storeHalves(into.addr, .{ try b.arith(.xor, lo, minus_one), try b.arith(.xor, hi, minus_one) });
                    const zero = try b.constant(0);
                    return b.storeHalves(into.addr, try b.wideSub(.{ zero, zero }, operand.halves));
                },
            },
            .cast => |*cast| return b.lowerCast(into, cast),
            .discriminant => |*source| discriminant: {
                const of = try b.placeOf(source);
                const kind = try b.scalarAt(into, "a discriminant");
                if (isWide(kind)) return b.storeHalves(into.addr, try b.wideDiscriminantOf(of));
                break :discriminant try b.discriminantOf(of, kind);
            },
            .thread_local_ref => |ref| .{ .v = try b.threadLocal(ref.symbol), .kind = try b.scalarAt(into, "the address of a static") },
            else => |*other| return b.unsupported("the rvalue `{s}`", .{@tagName(other.*)}),
        };
        try b.write(into, .{ .scalar = value });
    }

    fn scalarAt(b: *const Body, into: Place, comptime what: []const u8) codegen.Error!schema.Scalar {
        return switch (into.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => b.malformed(what ++ " is assigned to a place that holds no scalar", .{}),
        };
    }

    // ---- Arithmetic -----------------------------------------------------------------------------------------------

    const IntInfo = struct { bits: u32, signed: bool };

    fn intInfo(b: *const Body, kind: schema.Scalar) codegen.Error!IntInfo {
        return switch (kind.primitive) {
            .int => |int| if (int.bits > 64) b.unsupported("an integer of {d} bits", .{int.bits}) else .{ .bits = int.bits, .signed = int.signed },
            .bool => .{ .bits = 8, .signed = false },
            .pointer => .{ .bits = 64, .signed = false },
            .float => b.malformed("a float where an integer belongs", .{}),
        };
    }

    fn isFloat(kind: schema.Scalar) bool {
        return kind.primitive == .float;
    }

    /// The boolean a condition is: 1 when it holds.
    fn condition(b: *Body, c: Condition) codegen.Error!VReg {
        return b.compare(c.cond, c.x, c.y);
    }

    /// A boolean (0 or 1) from a comparison of two registers.
    fn compare(b: *Body, cond: ir.CondCode, x: VReg, y: VReg) codegen.Error!VReg {
        const result = b.vreg();
        const yes = b.label();
        const no = b.label();
        const join = b.label();
        try b.goIf(cond, x, y, yes, no);
        try b.bind(yes);
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = 1 } });
        try b.goTo(join);
        try b.bind(no);
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = 0 } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    fn condOf(op: schema.BinOp, signed: bool) ?ir.CondCode {
        return switch (op) {
            .eq => .eq,
            .ne => .ne,
            .lt => if (signed) .lt else .ult,
            .le => if (signed) .le else .ule,
            .gt => if (signed) .gt else .ugt,
            .ge => if (signed) .ge else .uge,
            else => null,
        };
    }

    fn binary(b: *Body, op: schema.BinOp, left: Value, right: Value, into: Place) codegen.Error!Value {
        if (isFloat(left.kind)) {
            const t = try b.tyOf(left.kind);
            switch (op) {
                inline .add, .sub, .mul, .div => |how| {
                    const v = b.vreg();
                    try b.emit(.{ .typed = .{ .op = @field(ir.TArith, @tagName(how)), .ty = t.asIr(), .dst = v, .a = left.v, .b = right.v } });
                    return .{ .v = v, .kind = left.kind };
                },
                .rem => return .{ .v = try b.callC(if (t == .f32) "fmodf" else "fmod", &.{ left.v, right.v }, t), .kind = left.kind },
                inline .eq, .ne, .lt, .le, .gt, .ge => |how| {
                    const v = b.vreg();
                    try b.emit(.{ .fcmp = .{ .cond = @field(ir.FCond, @tagName(how)), .ty = t.asIr(), .dst = v, .a = left.v, .b = right.v } });
                    return .{ .v = v, .kind = boolean };
                },
                else => return b.unsupported("the operator `{s}` on floats", .{@tagName(op)}),
            }
        }
        const info = try b.intInfo(left.kind);
        if (condOf(op, info.signed)) |cond| return .{ .v = try b.compare(cond, left.v, right.v), .kind = boolean };
        const result_kind = switch (into.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => left.kind,
        };
        const v: VReg = switch (op) {
            .add, .add_unchecked => try b.arith(.add, left.v, right.v),
            .sub, .sub_unchecked => try b.arith(.sub, left.v, right.v),
            .mul, .mul_unchecked => try b.arith(.mul, left.v, right.v),
            .bit_and => try b.arith(.@"and", left.v, right.v),
            .bit_or => try b.arith(.@"or", left.v, right.v),
            .bit_xor => try b.arith(.xor, left.v, right.v),
            .div, .rem => divided: {
                if (info.bits == 64 and !info.signed) {
                    const q, const r = try b.udiv(left.v, right.v);
                    break :divided if (op == .div) q else r;
                }
                // Narrower unsigned values are not negative as 64-bit integers, and signed ones are extended: a
                // signed division gives what Rust's does. MIR has checked the divisor and the overflow.
                break :divided try b.arith(if (op == .div) .sdiv else .srem, left.v, right.v);
            },
            .shl, .shl_unchecked, .shr, .shr_unchecked => shifted: {
                // The amount is taken modulo the width, as rustc's backends do.
                const amount = try b.arithImm(.@"and", right.v, info.bits - 1);
                const how: ir.Arith = switch (op) {
                    .shl, .shl_unchecked => .shl,
                    else => if (info.signed) .sar else .shr,
                };
                break :shifted try b.arith(how, left.v, amount);
            },
            else => return b.unsupported("the operator `{s}`", .{@tagName(op)}),
        };
        return .{ .v = v, .kind = result_kind };
    }

    /// Unsigned 64-bit division and remainder, from zjit's signed ones.
    fn udiv(b: *Body, n: VReg, d: VReg) codegen.Error!struct { VReg, VReg } {
        const q = b.vreg();
        const r = b.vreg();
        const zero = try b.constant(0);
        const one = try b.constant(1);
        const big_divisor = b.label();
        const small_divisor = b.label();
        const big_dividend = b.label();
        const plain = b.label();
        const fixed = b.label();
        const join = b.label();
        // A divisor of 2^63 or more goes into the dividend at most once.
        try b.goIf(.lt, d, zero, big_divisor, small_divisor);
        try b.bind(big_divisor);
        const once = try b.compare(.uge, n, d);
        try b.emit(.{ .copy = .{ .dst = q, .src = once } });
        const taken = try b.arith(.mul, once, d);
        try b.emit(.{ .arith = .{ .op = .sub, .dst = r, .a = n, .b = taken } });
        try b.goTo(join);
        try b.bind(small_divisor);
        try b.goIf(.lt, n, zero, big_dividend, plain);
        try b.bind(plain);
        try b.emit(.{ .arith = .{ .op = .sdiv, .dst = q, .a = n, .b = d } });
        try b.emit(.{ .arith = .{ .op = .srem, .dst = r, .a = n, .b = d } });
        try b.goTo(join);
        // The dividend halved fits: the quotient of the half, doubled, is at most one short.
        try b.bind(big_dividend);
        const half = try b.arith(.shr, n, one);
        const half_q = try b.arith(.sdiv, half, d);
        try b.emit(.{ .arith = .{ .op = .shl, .dst = q, .a = half_q, .b = one } });
        const product = try b.arith(.mul, q, d);
        try b.emit(.{ .arith = .{ .op = .sub, .dst = r, .a = n, .b = product } });
        try b.goIf(.uge, r, d, fixed, join);
        try b.bind(fixed);
        try b.emit(.{ .arith = .{ .op = .add, .dst = q, .a = q, .b = one } });
        try b.emit(.{ .arith = .{ .op = .sub, .dst = r, .a = r, .b = d } });
        try b.goTo(join);
        try b.bind(join);
        return .{ q, r };
    }

    /// Re-extends the low `bits` of a register as the type does.
    fn extend(b: *Body, v: VReg, info: IntInfo) codegen.Error!VReg {
        if (info.bits >= 64) return v;
        const shift: i64 = 64 - @as(i64, info.bits);
        const up = try b.arithImm(.shl, v, shift);
        return b.arithImm(if (info.signed) .sar else .shr, up, shift);
    }

    fn checkedOp(b: *Body, op: schema.BinOp, left: Value, right: Value) codegen.Error!struct { Value, Condition } {
        const info = try b.intInfo(left.kind);
        const how: ir.Arith = switch (op) {
            .add => .add,
            .sub => .sub,
            .mul => .mul,
            else => return b.unsupported("the checked operator `{s}`", .{@tagName(op)}),
        };
        const r = try b.arith(how, left.v, right.v);
        const overflowed: Condition = if (info.bits < 64)
            // The operands are extended, so the exact result fits 64 bits; it overflowed if it does not survive the
            // trip through the type.
            .{ .cond = .ne, .x = try b.extend(r, info), .y = r }
        else switch (op) {
            .add => if (info.signed) signed: {
                const x = try b.arith(.xor, left.v, r);
                const y = try b.arith(.xor, right.v, r);
                break :signed .{ .cond = .lt, .x = try b.arith(.@"and", x, y), .y = try b.constant(0) };
            } else .{ .cond = .ult, .x = r, .y = left.v },
            .sub => if (info.signed) signed: {
                const x = try b.arith(.xor, left.v, right.v);
                const y = try b.arith(.xor, left.v, r);
                break :signed .{ .cond = .lt, .x = try b.arith(.@"and", x, y), .y = try b.constant(0) };
            } else .{ .cond = .ult, .x = left.v, .y = right.v },
            else => .{ .cond = .ne, .x = try b.mulOverflow(left.v, right.v, r, info.signed), .y = try b.constant(0) },
        };
        return .{ .{ .v = r, .kind = left.kind }, overflowed };
    }

    /// `left op right` clamped to the bounds of the type: the bound the exact result went past when it overflowed.
    fn saturating(b: *Body, op: schema.BinOp, left: Value, right: Value) codegen.Error!Value {
        const info = try b.intInfo(left.kind);
        const wrapped, const overflowed = try b.checkedOp(op, left, right);
        const result = b.vreg();
        try b.emit(.{ .copy = .{ .dst = result, .src = wrapped.v } });
        const zero = try b.constant(0);
        const clamp = b.label();
        const join = b.label();
        try b.goIf(overflowed.cond, overflowed.x, overflowed.y, clamp, join);
        try b.bind(clamp);
        const max: i64 = if (info.bits >= 64)
            (if (info.signed) std.math.maxInt(i64) else -1)
        else if (info.signed)
            (@as(i64, 1) << @intCast(info.bits - 1)) - 1
        else
            (@as(i64, 1) << @intCast(info.bits)) - 1;
        if (info.signed) {
            // Past the top when adding a positive number or subtracting a negative one, past the bottom otherwise.
            const min = -max - 1;
            const negative = b.label();
            const positive = b.label();
            try b.goIf(.lt, right.v, zero, negative, positive);
            try b.bind(positive);
            try b.emit(.{ .@"const" = .{ .dst = result, .imm = if (op == .add) max else min } });
            try b.goTo(join);
            try b.bind(negative);
            try b.emit(.{ .@"const" = .{ .dst = result, .imm = if (op == .add) min else max } });
        } else {
            try b.emit(.{ .@"const" = .{ .dst = result, .imm = if (op == .add) max else 0 } });
        }
        try b.goTo(join);
        try b.bind(join);
        return .{ .v = result, .kind = left.kind };
    }

    /// Whether `r`, the wrapped product of `x` and `y`, is not the exact one: it is not when dividing it by `x`
    /// does not give `y` back.
    fn mulOverflow(b: *Body, x: VReg, y: VReg, r: VReg, signed: bool) codegen.Error!VReg {
        const result = b.vreg();
        const zero = try b.constant(0);
        const nonzero = b.label();
        const join = b.label();
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = 0 } });
        try b.goIf(.ne, x, zero, nonzero, join);
        try b.bind(nonzero);
        if (signed) {
            // `minInt / -1` traps: with -1 as `x`, the product overflows exactly when `y` is `minInt`.
            const minus_one = try b.constant(-1);
            const special = b.label();
            const divide = b.label();
            try b.goIf(.eq, x, minus_one, special, divide);
            try b.bind(special);
            const is_min = try b.compare(.eq, y, try b.constant(std.math.minInt(i64)));
            try b.emit(.{ .copy = .{ .dst = result, .src = is_min } });
            try b.goTo(join);
            try b.bind(divide);
            const back = try b.arith(.sdiv, r, x);
            try b.emit(.{ .copy = .{ .dst = result, .src = try b.compare(.ne, back, y) } });
        } else {
            const back, _ = try b.udiv(r, x);
            try b.emit(.{ .copy = .{ .dst = result, .src = try b.compare(.ne, back, y) } });
        }
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    /// `Ord::cmp` of two scalars: -1, 0 or 1 in the ordering's integer.
    fn threeWay(b: *Body, left: Value, right: Value, to: schema.Scalar) codegen.Error!Value {
        if (isFloat(left.kind)) return b.unsupported("a three-way comparison of floats", .{});
        const info = try b.intInfo(left.kind);
        const less = try b.compare(if (info.signed) .lt else .ult, left.v, right.v);
        const greater = try b.compare(if (info.signed) .gt else .ugt, left.v, right.v);
        return .{ .v = try b.arith(.sub, greater, less), .kind = to };
    }

    fn unary(b: *Body, op: schema.UnOp, operand: Value) codegen.Error!Value {
        if (isFloat(operand.kind)) {
            if (op != .neg) return b.malformed("the operator `{s}` on a float", .{@tagName(op)});
            // Flips the sign bit, through memory: zjit has no moves between float and integer registers.
            const t = try b.tyOf(operand.kind);
            const scratch = try b.slot(word, word);
            const base, const disp = try b.based(scratch);
            const as_float: Access = .{ .ty = t.asIr() };
            const as_bits: Access = if (t == .f32) .{ .width = .w32 } else .word;
            try b.store(as_float, base, disp, operand.v);
            const bits = b.vreg();
            try b.load(bits, as_bits, base, disp);
            const flipped = try b.arithImm(.xor, bits, if (t == .f32) f32_sign else f64_sign);
            try b.store(as_bits, base, disp, flipped);
            const v = b.vreg();
            try b.load(v, as_float, base, disp);
            return .{ .v = v, .kind = operand.kind };
        }
        const v = switch (op) {
            .not => try b.arithImm(.xor, operand.v, if (operand.kind.primitive == .bool) 1 else -1),
            .neg => try b.arith(.sub, try b.constant(0), operand.v),
            .ptr_metadata => return b.malformed("pointer metadata as an operator", .{}),
        };
        return .{ .v = v, .kind = operand.kind };
    }

    // ---- 128-bit integers -----------------------------------------------------------------------------------------
    //
    // zjit's registers are 64 bits wide: a 128-bit integer is two halves in memory, low half first, loaded into two
    // registers for each operation. What needs more than 64-bit instructions calls compiler-rt, which every Rust
    // program links (`compiler_builtins`); it takes and returns the value in a register pair as the C ABI does.

    const Wide = struct { halves: [2]VReg, signed: bool };

    /// The halves of an operand that is a 128-bit integer, null for any other operand.
    fn wideOperand(b: *Body, operand: *const schema.Operand) codegen.Error!?Wide {
        return b.wideIn(try b.read(operand));
    }

    /// The halves of a value that is a 128-bit integer (which is read as memory), null for any other value.
    fn wideIn(b: *Body, value: Read) codegen.Error!?Wide {
        const place = switch (value) {
            .memory => |place| place,
            else => return null,
        };
        const kind = switch (place.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => return null,
        };
        if (!isWide(kind)) return null;
        return .{ .halves = try b.halves(place.addr), .signed = kind.primitive.int.signed };
    }

    fn halves(b: *Body, from: Addr) codegen.Error![2]VReg {
        const base, const disp = try b.based(from);
        const lo = b.vreg();
        const hi = b.vreg();
        try b.load(lo, .word, base, disp);
        try b.load(hi, .word, base, disp + half_bytes);
        return .{ lo, hi };
    }

    fn storeHalves(b: *Body, into: Addr, value: [2]VReg) codegen.Error!void {
        const base, const disp = try b.based(into);
        try b.store(.word, base, disp, value[0]);
        try b.store(.word, base, disp + half_bytes, value[1]);
    }

    fn wideAdd(b: *Body, x: [2]VReg, y: [2]VReg) codegen.Error![2]VReg {
        const lo = try b.arith(.add, x[0], y[0]);
        const carry = try b.compare(.ult, lo, x[0]);
        return .{ lo, try b.arith(.add, try b.arith(.add, x[1], y[1]), carry) };
    }

    fn wideSub(b: *Body, x: [2]VReg, y: [2]VReg) codegen.Error![2]VReg {
        const borrow = try b.compare(.ult, x[0], y[0]);
        const lo = try b.arith(.sub, x[0], y[0]);
        return .{ lo, try b.arith(.sub, try b.arith(.sub, x[1], y[1]), borrow) };
    }

    /// Calls a compiler-rt function of two 128-bit integers (or one and a shift amount) that returns one.
    fn wideCall(b: *Body, name: []const u8, args: []const VReg) codegen.Error![2]VReg {
        _ = try b.u.named(name);
        return b.emitCall(.{ .name = name }, args, .{ .ret2 = .i64 });
    }

    /// Two wide pointers are equal where both their addresses and what they carry are.
    fn widePointersEqual(b: *Body, op: schema.BinOp, left: Read, right: Read) codegen.Error!VReg {
        const x = try b.pointerPair(left);
        const y = try b.pointerPair(right);
        const differ = try b.arith(.@"or", try b.arith(.xor, x[0].v, y[0].v), try b.arith(.xor, x[1].v, y[1].v));
        return b.compare(if (op == .eq) .eq else .ne, differ, try b.constant(0));
    }

    fn pointerPair(b: *Body, operand: Read) codegen.Error![2]Value {
        const wide = switch (operand) {
            .memory => |wide| wide,
            else => return b.malformed("a wide pointer compared with a thin one", .{}),
        };
        return switch (wide.layout.repr) {
            .scalar_pair => |pair| b.loadPair(wide.addr, pair),
            else => b.malformed("a wide pointer that is not a pair of scalars", .{}),
        };
    }

    /// A boolean from a comparison of two 128-bit integers: the high halves decide unless they are equal, then the
    /// low halves, unsigned.
    fn wideCompare(b: *Body, op: schema.BinOp, x: Wide, y: Wide) codegen.Error!VReg {
        if (op == .eq or op == .ne) {
            const differ = try b.arith(.@"or", try b.arith(.xor, x.halves[0], y.halves[0]), try b.arith(.xor, x.halves[1], y.halves[1]));
            return b.compare(if (op == .eq) .eq else .ne, differ, try b.constant(0));
        }
        const strict: schema.BinOp = switch (op) {
            .lt, .le => .lt,
            .gt, .ge => .gt,
            else => return b.malformed("the operator `{s}` as a comparison", .{@tagName(op)}),
        };
        const result = b.vreg();
        const high_equal = b.label();
        const high_differ = b.label();
        const join = b.label();
        try b.goIf(.eq, x.halves[1], y.halves[1], high_equal, high_differ);
        try b.bind(high_differ);
        const by_high = try b.compare(condOf(strict, x.signed).?, x.halves[1], y.halves[1]);
        try b.emit(.{ .copy = .{ .dst = result, .src = by_high } });
        try b.goTo(join);
        try b.bind(high_equal);
        const by_low = try b.compare(condOf(op, false).?, x.halves[0], y.halves[0]);
        try b.emit(.{ .copy = .{ .dst = result, .src = by_low } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    fn wideThreeWay(b: *Body, x: Wide, y: Wide, to: schema.Scalar) codegen.Error!Value {
        // -1, 0 or 1: (x > y) - (x < y).
        const greater = try b.wideCompare(.gt, x, y);
        const less = try b.wideCompare(.lt, x, y);
        return .{ .v = try b.arith(.sub, greater, less), .kind = to };
    }

    fn wideBinary(b: *Body, op: schema.BinOp, x: Wide, right: Read, into: Place) codegen.Error!void {
        if (condOf(op, x.signed) != null) {
            const y = try b.wideFrom(right, x.signed);
            return b.write(into, .{ .scalar = .{ .v = try b.wideCompare(op, x, y), .kind = boolean } });
        }
        const lo, const hi = x.halves;
        const result: [2]VReg = switch (op) {
            .shl, .shl_unchecked, .shr, .shr_unchecked => shifted: {
                // The amount is taken modulo the width, as rustc's backends do; it may be of any integer type.
                const amount = (try b.wideFrom(right, false)).halves[0];
                const masked = try b.arithImm(.@"and", amount, wide_shift_mask);
                const name: []const u8 = switch (op) {
                    .shl, .shl_unchecked => "__ashlti3",
                    else => if (x.signed) "__ashrti3" else "__lshrti3",
                };
                break :shifted try b.wideCall(name, &.{ lo, hi, masked });
            },
            else => arith: {
                const y = (try b.wideFrom(right, x.signed)).halves;
                break :arith switch (op) {
                    .add, .add_unchecked => try b.wideAdd(x.halves, y),
                    .sub, .sub_unchecked => try b.wideSub(x.halves, y),
                    .bit_and => .{ try b.arith(.@"and", lo, y[0]), try b.arith(.@"and", hi, y[1]) },
                    .bit_or => .{ try b.arith(.@"or", lo, y[0]), try b.arith(.@"or", hi, y[1]) },
                    .bit_xor => .{ try b.arith(.xor, lo, y[0]), try b.arith(.xor, hi, y[1]) },
                    .mul, .mul_unchecked => try b.wideCall("__multi3", &.{ lo, hi, y[0], y[1] }),
                    // MIR has checked the divisor and the overflow.
                    .div => try b.wideCall(if (x.signed) "__divti3" else "__udivti3", &.{ lo, hi, y[0], y[1] }),
                    .rem => try b.wideCall(if (x.signed) "__modti3" else "__umodti3", &.{ lo, hi, y[0], y[1] }),
                    else => return b.unsupported("the operator `{s}` on 128-bit integers", .{@tagName(op)}),
                };
            },
        };
        try b.storeHalves(into.addr, result);
    }

    /// The halves of a value that is a 128-bit integer or a narrower one, extended as its type is signed or not.
    fn wideFrom(b: *Body, value: Read, signed: bool) codegen.Error!Wide {
        switch (value) {
            .memory => |place| return .{ .halves = try b.halves(place.addr), .signed = signed },
            .scalar => |scalar| {
                if (isFloat(scalar.kind)) return b.malformed("a float where an integer belongs", .{});
                const is_signed = scalar.kind.primitive == .int and scalar.kind.primitive.int.signed;
                const hi = if (is_signed) try b.arithImm(.sar, scalar.v, sign_shift) else try b.constant(0);
                return .{ .halves = .{ scalar.v, hi }, .signed = signed };
            },
            .nothing => return b.malformed("a value without a size where an integer belongs", .{}),
        }
    }

    /// Stores the wrapped result of a checked operator at `into` and returns whether it overflowed.
    fn wideChecked(b: *Body, op: schema.BinOp, x: Wide, y: Wide, into: Addr) codegen.Error!VReg {
        const zero = try b.constant(0);
        switch (op) {
            .add, .sub => {
                const r = if (op == .add) try b.wideAdd(x.halves, y.halves) else try b.wideSub(x.halves, y.halves);
                try b.storeHalves(into, r);
                const result: Wide = .{ .halves = r, .signed = x.signed };
                if (!x.signed) return b.wideCompare(.lt, if (op == .add) result else x, if (op == .add) x else y);
                // Signed: the sign of the result is wrong, which the high halves tell.
                const a = try b.arith(.xor, x.halves[1], r[1]);
                const c = if (op == .add) try b.arith(.xor, y.halves[1], r[1]) else try b.arith(.xor, x.halves[1], y.halves[1]);
                return b.compare(.lt, try b.arith(.@"and", a, c), zero);
            },
            .mul => {
                if (x.signed) {
                    // compiler-rt's checked product: the overflow flag is an `int` it writes through a pointer.
                    const flag = try b.slot(word, word);
                    try b.storeScalar(.{ .v = zero, .kind = usize_kind }, flag, usize_kind);
                    const r = try b.wideCall("__muloti4", &.{ x.halves[0], x.halves[1], y.halves[0], y.halves[1], try b.pointer(flag) });
                    try b.storeHalves(into, r);
                    const base, const disp = try b.based(flag);
                    const overflowed = b.vreg();
                    try b.load(overflowed, .{ .width = .w32, .signed = true }, base, disp);
                    return b.compare(.ne, overflowed, zero);
                }
                // Unsigned: the wrapped product is exact when dividing it by a nonzero `x` gives `y` back.
                const r = try b.wideCall("__multi3", &.{ x.halves[0], x.halves[1], y.halves[0], y.halves[1] });
                try b.storeHalves(into, r);
                const result = b.vreg();
                const nonzero = b.label();
                const exact = b.label();
                const join = b.label();
                const x_bits = try b.arith(.@"or", x.halves[0], x.halves[1]);
                try b.goIf(.eq, x_bits, zero, exact, nonzero);
                try b.bind(nonzero);
                const back = try b.wideCall("__udivti3", &.{ r[0], r[1], x.halves[0], x.halves[1] });
                const differs = try b.wideCompare(.ne, .{ .halves = back, .signed = false }, y);
                try b.emit(.{ .copy = .{ .dst = result, .src = differs } });
                try b.goTo(join);
                try b.bind(exact);
                try b.emit(.{ .@"const" = .{ .dst = result, .imm = 0 } });
                try b.goTo(join);
                try b.bind(join);
                return result;
            },
            else => return b.unsupported("the checked operator `{s}` on 128-bit integers", .{@tagName(op)}),
        }
    }

    /// `saturating_add` / `saturating_sub` of 128-bit integers: the checked result, or the end of the type it went
    /// past (for a signed one, the sign of `y` says which).
    fn wideSaturating(b: *Body, op: schema.BinOp, x: Wide, y: Wide, into: Addr) codegen.Error!void {
        const overflowed = try b.wideChecked(op, x, y, into);
        const zero = try b.constant(0);
        const clamp = b.label();
        const join = b.label();
        try b.goIf(.ne, overflowed, zero, clamp, join);
        try b.bind(clamp);
        const max: [2]i64 = if (x.signed) .{ -1, std.math.maxInt(i64) } else .{ -1, -1 };
        const min: [2]i64 = if (x.signed) .{ 0, std.math.minInt(i64) } else .{ 0, 0 };
        if (x.signed) {
            const negative = b.label();
            const positive = b.label();
            try b.goIf(.lt, y.halves[1], zero, negative, positive);
            try b.bind(positive);
            try b.storeHalves(into, try b.wideConstant(if (op == .add) max else min));
            try b.goTo(join);
            try b.bind(negative);
            try b.storeHalves(into, try b.wideConstant(if (op == .add) min else max));
        } else try b.storeHalves(into, try b.wideConstant(if (op == .add) max else min));
        try b.goTo(join);
        try b.bind(join);
    }

    fn wideConstant(b: *Body, words: [2]i64) codegen.Error![2]VReg {
        return .{ try b.constant(words[0]), try b.constant(words[1]) };
    }

    /// A float as a 128-bit integer the way Rust's `as` does it (`floatToInt`): 0 for NaN, the ends of the type past
    /// them, and compiler-rt's conversion toward zero in between.
    fn floatToWide(b: *Body, from: Value, signed: bool, into: Addr) codegen.Error!void {
        const t = try b.tyOf(from.kind);
        const float = t.asIr();
        const name: []const u8 = switch (t) {
            .f32 => if (signed) "__fixsfti" else "__fixunssfti",
            .f64 => if (signed) "__fixdfti" else "__fixunsdfti",
            else => return b.malformed("the cast `float_to_int` of a value that is not a scalar float", .{}),
        };
        // Powers of two, exact in either float width: at or past the first, the largest value; before the second
        // (below -2^127, or at -1 and below for an unsigned result, which truncates to 0 above it), the smallest.
        const upper = try b.floatConst(t, std.math.ldexp(@as(f64, 1), if (signed) 127 else 128));
        const lowest = try b.floatConst(t, if (signed) -std.math.ldexp(@as(f64, 1), 127) else -1.0);
        const max: [2]i64 = if (signed) .{ -1, std.math.maxInt(i64) } else .{ -1, -1 };
        const min: [2]i64 = if (signed) .{ 0, std.math.minInt(i64) } else .{ 0, 0 };
        const zero = try b.constant(0);
        const join = b.label();
        const nan = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .ne, .ty = float, .dst = nan, .a = from.v, .b = from.v } });
        try b.storeHalves(into, try b.wideConstant(.{ 0, 0 }));
        const not_nan = b.label();
        try b.goIf(.ne, nan, zero, join, not_nan);
        try b.bind(not_nan);
        const too_big = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .ge, .ty = float, .dst = too_big, .a = from.v, .b = upper } });
        const not_above = b.label();
        const above = b.label();
        try b.goIf(.ne, too_big, zero, above, not_above);
        try b.bind(above);
        try b.storeHalves(into, try b.wideConstant(max));
        try b.goTo(join);
        try b.bind(not_above);
        const too_small = b.vreg();
        // -2^127 itself converts exactly; an unsigned result is 0 from -1 down.
        try b.emit(.{ .fcmp = .{ .cond = if (signed) .lt else .le, .ty = float, .dst = too_small, .a = from.v, .b = lowest } });
        const inside = b.label();
        const below = b.label();
        try b.goIf(.ne, too_small, zero, below, inside);
        try b.bind(below);
        try b.storeHalves(into, try b.wideConstant(min));
        try b.goTo(join);
        try b.bind(inside);
        _ = try b.u.named(name);
        try b.storeHalves(into, try b.emitCall(.{ .name = name }, &.{from.v}, .{ .ret2 = .i64 }));
        try b.goTo(join);
        try b.bind(join);
    }

    fn castFromWide(b: *Body, into: Place, kind: schema.CastKind, wide: Wide, to: schema.Scalar) codegen.Error!void {
        const lo, const hi = wide.halves;
        switch (kind) {
            // The store takes the width of the result: the low half, truncated.
            .int_to_int => {
                if (isFloat(to)) return b.malformed("the cast `int_to_int` to a float", .{});
                if (isWide(to)) return b.storeHalves(into.addr, wide.halves);
                return b.write(into, .{ .scalar = .{ .v = lo, .kind = to } });
            },
            .int_to_float => {
                const t = try b.tyOf(to);
                const name: []const u8 = switch (t) {
                    .f32 => if (wide.signed) "__floattisf" else "__floatuntisf",
                    .f64 => if (wide.signed) "__floattidf" else "__floatuntidf",
                    else => return b.malformed("the cast `int_to_float` to a value that is not a scalar float", .{}),
                };
                return b.write(into, .{ .scalar = .{ .v = try b.callC(name, &.{ lo, hi }, t), .kind = to } });
            },
            else => return b.unsupported("the cast `{s}` of a 128-bit integer", .{@tagName(kind)}),
        }
    }

    // ---- Casts ----------------------------------------------------------------------------------------------------

    fn lowerCast(b: *Body, into: Place, cast: *const @FieldType(schema.Rvalue, "cast")) codegen.Error!void {
        const u = b.u;
        const scalar: ?schema.Scalar = switch (into.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => null,
        };
        switch (cast.kind) {
            inline .reify_fn_pointer, .closure_fn_pointer => |reified| {
                const kind = scalar orelse return b.malformed("a function pointer that is not a scalar", .{});
                const v = try b.symbolAddress(try u.symbolOf(reified.symbol), 0, u.internal[reified.symbol.index()]);
                return b.write(into, .{ .scalar = .{ .v = v, .kind = kind } });
            },
            .unsize => |unsize| return b.lowerUnsize(into, try b.read(&cast.operand), unsize.metadata),
            .transmute, .box_deref_transmute => return b.lowerTransmute(into, try b.read(&cast.operand)),
            .ptr_to_ptr, .mut_to_const_pointer => {
                const operand = try b.read(&cast.operand);
                if (operand == .memory) {
                    const from = operand.memory;
                    const pair = switch (from.layout.repr) {
                        .scalar_pair => |pair| pair,
                        else => return b.malformed("a pointer cast of a value that is no pointer", .{}),
                    };
                    if (scalar) |thin| {
                        const address = try b.loadScalar(from.addr, pair.a);
                        return b.write(into, .{ .scalar = .{ .v = address.v, .kind = thin } });
                    }
                    return b.write(into, operand);
                }
                const to = scalar orelse return b.malformed("a pointer cast to a value that is no pointer", .{});
                return b.write(into, .{ .scalar = .{ .v = (try b.scalarIn(operand, null)).v, .kind = to } });
            },
            else => {},
        }
        const to = scalar orelse return b.unsupported("the cast `{s}` to a value that is not a scalar", .{@tagName(cast.kind)});
        const operand = try b.read(&cast.operand);
        if (try b.wideIn(operand)) |wide| return b.castFromWide(into, cast.kind, wide, to);
        if (isWide(to)) {
            if (cast.kind == .float_to_int) return b.floatToWide(try b.scalarIn(operand, .float), to.primitive.int.signed, into.addr);
            if (cast.kind != .int_to_int) return b.unsupported("the cast `{s}` to a 128-bit integer", .{@tagName(cast.kind)});
            const from = try b.scalarIn(operand, null);
            if (isFloat(from.kind)) return b.malformed("the cast `int_to_int` of a float", .{});
            // The load extended the operand as its type is signed or not; the high half continues it.
            const signed = from.kind.primitive == .int and from.kind.primitive.int.signed;
            const hi = if (signed) try b.arithImm(.sar, from.v, sign_shift) else try b.constant(0);
            return b.storeHalves(into.addr, .{ from.v, hi });
        }
        const from = try b.scalarIn(operand, null);
        const v: VReg = switch (cast.kind) {
            .int_to_float => try b.intToFloat(from, to),
            .float_to_int => try b.floatToInt(from, to),
            .float_to_float => converted: {
                const t_from = try b.tyOf(from.kind);
                const t_to = try b.tyOf(to);
                if (t_from == t_to) break :converted from.v;
                const v = b.vreg();
                try b.emit(.{ .cvt = .{ .to = t_to.asIr(), .from = t_from.asIr(), .dst = v, .src = from.v } });
                break :converted v;
            },
            // Between integers and pointers: the store takes the width of the result, and the load extended the
            // operand as its type is signed or not, which together is what `as` does.
            .int_to_int, .pointer_expose_address, .pointer_with_exposed_provenance, .fn_ptr_to_ptr, .unsafe_fn_pointer, .array_to_pointer, .subtype => same: {
                if (isFloat(from.kind) or isFloat(to)) return b.malformed("the cast `{s}` of a float", .{@tagName(cast.kind)});
                break :same from.v;
            },
            else => return b.unsupported("the cast `{s}`", .{@tagName(cast.kind)}),
        };
        try b.write(into, .{ .scalar = .{ .v = v, .kind = to } });
    }

    fn intToFloat(b: *Body, from: Value, to: schema.Scalar) codegen.Error!VReg {
        const info = try b.intInfo(from.kind);
        const t = try b.tyOf(to);
        const v = b.vreg();
        if (info.bits < 64 or info.signed) {
            try b.emit(.{ .cvt = .{ .to = t.asIr(), .from = .i64, .dst = v, .src = from.v } });
            return v;
        }
        // An unsigned value of 2^63 or more: halved with the low bit kept, so that it rounds the same, and doubled.
        const zero = try b.constant(0);
        const plain = b.label();
        const big = b.label();
        const join = b.label();
        try b.goIf(.lt, from.v, zero, big, plain);
        try b.bind(plain);
        try b.emit(.{ .cvt = .{ .to = t.asIr(), .from = .i64, .dst = v, .src = from.v } });
        try b.goTo(join);
        try b.bind(big);
        const half = try b.arithImm(.shr, from.v, 1);
        const low = try b.arithImm(.@"and", from.v, 1);
        const kept = try b.arith(.@"or", half, low);
        const h = b.vreg();
        try b.emit(.{ .cvt = .{ .to = t.asIr(), .from = .i64, .dst = h, .src = kept } });
        try b.emit(.{ .typed = .{ .op = .add, .ty = t.asIr(), .dst = v, .a = h, .b = h } });
        try b.goTo(join);
        try b.bind(join);
        return v;
    }

    /// A float as an integer the way Rust's `as` does it: toward zero, saturating at the ends of the type, and 0 for
    /// NaN.
    fn floatToInt(b: *Body, from: Value, to: schema.Scalar) codegen.Error!VReg {
        const info = try b.intInfo(to);
        const t = try b.tyOf(from.kind);
        const float = t.asIr();
        const result = b.vreg();
        const join = b.label();
        const bits_shift: u6 = @intCast(64 - info.bits);
        const max_value: i64 = if (info.signed) @as(i64, std.math.maxInt(i64)) >> bits_shift else if (info.bits == 64) -1 else (@as(i64, 1) << @intCast(info.bits)) - 1;
        const min_value: i64 = if (info.signed) @as(i64, std.math.minInt(i64)) >> bits_shift else 0;
        // Powers of two, exact in either float width: at or past the first, the result is the largest value; at or
        // before the second, the smallest.
        const upper = try b.floatConst(t, std.math.ldexp(@as(f64, 1), @intCast(if (info.signed) info.bits - 1 else info.bits)));
        const lowest = try b.floatConst(t, if (info.signed) -std.math.ldexp(@as(f64, 1), @intCast(info.bits - 1)) else -1.0);
        const zero = try b.constant(0);

        const nan = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .ne, .ty = float, .dst = nan, .a = from.v, .b = from.v } });
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = 0 } });
        const not_nan = b.label();
        try b.goIf(.ne, nan, zero, join, not_nan);
        try b.bind(not_nan);
        const too_big = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .ge, .ty = float, .dst = too_big, .a = from.v, .b = upper } });
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = max_value } });
        const not_above = b.label();
        try b.goIf(.ne, too_big, zero, join, not_above);
        try b.bind(not_above);
        const too_small = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .le, .ty = float, .dst = too_small, .a = from.v, .b = lowest } });
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = min_value } });
        const inside = b.label();
        try b.goIf(.ne, too_small, zero, join, inside);
        try b.bind(inside);
        if (info.bits == 64 and !info.signed) {
            // 2^63 and up do not fit a signed conversion: what is past 2^63 is converted, and 2^63 added back.
            const half = try b.floatConst(t, std.math.ldexp(@as(f64, 1), 63));
            const high = b.vreg();
            try b.emit(.{ .fcmp = .{ .cond = .ge, .ty = float, .dst = high, .a = from.v, .b = half } });
            const upper_half = b.label();
            const lower_half = b.label();
            try b.goIf(.ne, high, zero, upper_half, lower_half);
            try b.bind(upper_half);
            const rest = b.vreg();
            try b.emit(.{ .typed = .{ .op = .sub, .ty = float, .dst = rest, .a = from.v, .b = half } });
            const converted = b.vreg();
            try b.emit(.{ .cvt = .{ .to = .i64, .from = float, .dst = converted, .src = rest } });
            try b.emit(.{ .arith = .{ .op = .xor, .dst = result, .a = converted, .b = try b.constant(std.math.minInt(i64)) } });
            try b.goTo(join);
            try b.bind(lower_half);
        }
        try b.emit(.{ .cvt = .{ .to = .i64, .from = float, .dst = result, .src = from.v } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    fn floatConst(b: *Body, t: Ty, value: f64) codegen.Error!VReg {
        const v = b.vreg();
        const bits: u64 = if (t == .f32) @as(u32, @bitCast(@as(f32, @floatCast(value)))) else @bitCast(value);
        try b.fconst(v, t, bits);
        return v;
    }

    fn lowerUnsize(b: *Body, into: Place, operand: Read, metadata: schema.UnsizeMetadata) codegen.Error!void {
        const pair = switch (into.layout.repr) {
            .scalar_pair => |pair| pair,
            else => return b.unsupported("an unsizing cast to `{f}`, which is not a pair of scalars", .{b.u.typeLabel(into.ty)}),
        };
        const address: Value, const carried: ?Value = switch (operand) {
            .scalar => |thin| .{ thin, null },
            .memory => |wide| switch (wide.layout.repr) {
                .scalar_pair => |from| both: {
                    const x, const y = try b.loadPair(wide.addr, from);
                    break :both .{ x, y };
                },
                else => return b.unsupported("an unsizing cast of a value that is not a pair of scalars", .{}),
            },
            .nothing => return b.malformed("an unsizing cast of a value without a size", .{}),
        };
        if (address.kind.primitive != .pointer) return b.malformed("an unsizing cast of a value that is no pointer", .{});
        if ((carried != null) != (metadata == .upcast)) return b.malformed("an unsizing cast of a pointer that carries what it should not", .{});
        const extra: VReg = switch (metadata) {
            .length => |length| try b.constant(@bitCast(length.count)),
            .vtable => |vtable| try b.allocPointer(vtable.alloc, 0),
            .upcast => |upcast| if (upcast.slot) |entry| upcast_entry: {
                const v = b.vreg();
                try b.load(v, .word, carried.?.v, entry * word);
                break :upcast_entry v;
            } else carried.?.v,
        };
        try b.storePair(into.addr, pair, .{ .v = address.v, .kind = pair.a }, .{ .v = extra, .kind = pair.b });
    }

    fn lowerTransmute(b: *Body, into: Place, value: Read) codegen.Error!void {
        switch (value) {
            .nothing => try b.write(into, .nothing),
            // Stored as what it is: the place holds the same bytes whatever they are read as later.
            .scalar => |scalar| {
                if (try b.scalarBits(scalar.kind) != into.layout.size * 8) return b.malformed("a transmute between values of different sizes", .{});
                try b.storeScalar(scalar, into.addr, scalar.kind);
            },
            .memory => |from| {
                if (from.layout.size != into.layout.size) return b.malformed("a transmute between values of different sizes", .{});
                try b.copyBytes(into.addr, from.addr, into.layout.size);
            },
        }
    }

    fn scalarBits(b: *const Body, kind: schema.Scalar) codegen.Error!u64 {
        return switch (kind.primitive) {
            .bool => 8,
            .int => |int| int.bits,
            .pointer => word * 8,
            .float => |float| switch (float.format) {
                .f32 => 32,
                .f64 => 64,
                else => b.unsupported("the float format `{s}`", .{@tagName(float.format)}),
            },
        };
    }

    // ---- Values ---------------------------------------------------------------------------------------------------

    /// The address of an object symbol plus an offset.
    fn symbolAddress(b: *Body, sym: u32, addend: u64, direct: bool) codegen.Error!VReg {
        const v = b.vreg();
        const of = try b.symbolRef(b.u.module.symbols.items[sym].name, direct);
        const offset: i64 = @bitCast(addend);
        if (std.math.cast(i32, offset)) |small| {
            try b.emit(.{ .addr = .{ .dst = v, .sym = of, .addend = small } });
            return v;
        }
        try b.emit(.{ .addr = .{ .dst = v, .sym = of } });
        return b.arithImm(.add, v, offset);
    }

    /// The address of the calling thread's copy of a thread-local static, asked for where it is used.
    fn threadLocal(b: *Body, id: schema.SymbolId) codegen.Error!VReg {
        const symbol = &b.u.source.symbols[id.index()];
        if (symbol.kind != .static or !symbol.kind.static.thread_local) {
            return b.malformed("the address of `{s}`, which is not a thread-local static, is asked for per thread", .{symbol.name});
        }
        try b.u.dynamicTls();
        const v = b.vreg();
        const of = try b.symbolRef(b.u.module.symbols.items[try b.u.symbolOf(id)].name, false);
        // The address of a thread-local is a call that takes nothing: of the routine the platform has for it.
        try b.emit(.{ .call = .{ .dst = v, .addr = 0, .args = &.{}, .sym = of, .tls = true } });
        return v;
    }

    fn allocPointer(b: *Body, id: schema.AllocId, offset: u64) codegen.Error!VReg {
        return switch (try b.u.allocAddress(id, offset)) {
            .number => |number| b.constant(@bitCast(number)),
            .symbol => |target| b.symbolAddress(target.sym, target.addend, target.direct),
        };
    }

    const Typed = struct { read: Read, ty: ?schema.TypeId };

    fn typed(b: *Body, operand: *const schema.Operand) codegen.Error!Typed {
        switch (operand.*) {
            .copy, .move => |*source| {
                const place = try b.placeOf(source);
                return .{ .read = try b.readPlace(place), .ty = place.ty };
            },
            .constant => |*c| {
                const memory = switch (c.value) {
                    .zero_sized => return .{ .read = .nothing, .ty = c.ty },
                    .memory => |*memory| memory,
                };
                const layout = try b.sized(c.ty, "a constant");
                if (layout.size == 0) return .{ .read = .nothing, .ty = c.ty };
                if (memory.bytes.len / 2 != layout.size) {
                    return b.malformed("a constant of {d} bytes for a type of {d}", .{ memory.bytes.len / 2, layout.size });
                }
                const value: Read = switch (layout.repr) {
                    .scalar => |repr| if (!isWide(repr.scalar)) .{ .scalar = try b.scalarConstant(memory, repr.scalar) } else in_memory: {
                        const sym = try b.u.constant(memory, layout.@"align");
                        const v = try b.symbolAddress(sym, 0, true);
                        break :in_memory .{ .memory = .{ .addr = .{ .base = .{ .vreg = v } }, .ty = c.ty, .layout = layout } };
                    },
                    else => in_memory: {
                        const sym = try b.u.constant(memory, layout.@"align");
                        const v = try b.symbolAddress(sym, 0, true);
                        break :in_memory .{ .memory = .{ .addr = .{ .base = .{ .vreg = v } }, .ty = c.ty, .layout = layout } };
                    },
                };
                return .{ .read = value, .ty = c.ty };
            },
            .runtime_checks => |checks| return .{
                .read = .{ .scalar = .{ .v = try b.constant(@intFromBool(checks.value)), .kind = boolean } },
                .ty = null,
            },
        }
    }

    fn scalarConstant(b: *Body, memory: *const schema.Memory, kind: schema.Scalar) codegen.Error!Value {
        const size = memory.bytes.len / 2;
        if (memory.relocs.len != 0) {
            if (kind.primitive != .pointer) return b.malformed("a `{s}` constant that holds a pointer", .{@tagName(kind.primitive)});
            const reloc = memory.relocs[0];
            if (memory.relocs.len != 1 or reloc.offset != 0 or size != word) return b.malformed("a pointer constant that is not one pointer", .{});
            const addend = consts.integerOf(b.u.source, memory, 0, word)[0];
            return .{ .v = try b.allocPointer(reloc.alloc, addend), .kind = kind };
        }
        const uninit = std.mem.count(u8, memory.bytes, "__");
        if (uninit != 0 and uninit != size) return b.unsupported("a scalar constant that is initialised in part", .{});
        if (size > word) return b.unsupported("a scalar constant of {d} bytes", .{size});
        // An undefined value may be anything.
        const bits: u64 = if (uninit == size) 0 else consts.integerOf(b.u.source, memory, 0, size)[0];
        if (isFloat(kind)) {
            const t = try b.tyOf(kind);
            const v = b.vreg();
            try b.fconst(v, t, bits);
            return .{ .v = v, .kind = kind };
        }
        // The register holds the value extended as its type is signed or not, as a load would leave it.
        return .{ .v = try b.constant(try b.truncated(bits, try b.intInfo(kind))), .kind = kind };
    }

    /// The bits of `value` that fit the type, extended as a load of it would leave them.
    fn truncated(b: *const Body, value: u128, info: IntInfo) codegen.Error!i64 {
        _ = b;
        const low: u64 = @truncate(value);
        if (info.bits >= 64) return @bitCast(low);
        const shift: u6 = @intCast(64 - info.bits);
        if (info.signed) return @as(i64, @bitCast(low << shift)) >> shift;
        return @bitCast(low & ((@as(u64, 1) << @intCast(info.bits)) - 1));
    }

    fn read(b: *Body, operand: *const schema.Operand) codegen.Error!Read {
        return (try b.typed(operand)).read;
    }

    fn scalarOf(b: *Body, operand: *const schema.Operand, kind: ?std.meta.Tag(schema.Primitive)) codegen.Error!Value {
        return b.scalarIn(try b.read(operand), kind);
    }

    fn scalarIn(b: *const Body, value: Read, kind: ?std.meta.Tag(schema.Primitive)) codegen.Error!Value {
        const scalar = switch (value) {
            .scalar => |scalar| scalar,
            .nothing => return b.malformed("a value without a size where a scalar belongs", .{}),
            .memory => return b.malformed("a value that is not a scalar where one belongs", .{}),
        };
        if (kind) |expected| if (scalar.kind.primitive != expected) {
            return b.malformed("a `{s}` where a `{s}` belongs", .{ @tagName(scalar.kind.primitive), @tagName(expected) });
        };
        return scalar;
    }

    fn readPlace(b: *Body, place: Place) codegen.Error!Read {
        if (function.unsized(place.layout)) return b.unsupported("a value of the unsized type `{f}`", .{b.u.typeLabel(place.ty)});
        if (place.layout.size == 0) return .nothing;
        return switch (place.layout.repr) {
            .scalar => |repr| if (isWide(repr.scalar)) .{ .memory = place } else .{ .scalar = try b.loadScalar(place.addr, repr.scalar) },
            else => .{ .memory = place },
        };
    }

    fn write(b: *Body, into: Place, value: Read) codegen.Error!void {
        if (function.unsized(into.layout)) return b.unsupported("a value of the unsized type `{f}`", .{b.u.typeLabel(into.ty)});
        switch (value) {
            .nothing => if (into.layout.size != 0) return b.malformed("a value without a size is assigned to a place that has one", .{}),
            .scalar => |scalar| switch (into.layout.repr) {
                .scalar => |repr| try b.storeScalar(scalar, into.addr, repr.scalar),
                else => return b.malformed("a scalar is assigned to a place that holds none", .{}),
            },
            .memory => |from| {
                if (from.layout.size != into.layout.size) {
                    return b.malformed("a value of {d} bytes is assigned to a place of {d}", .{ from.layout.size, into.layout.size });
                }
                if (into.addr.base == .held) {
                    const kind = into.addr.base.held.kind;
                    return b.storeScalar(try b.loadScalar(from.addr, kind), into.addr, kind);
                }
                // A pair kept in two registers, on either side, has no bytes to copy: half by half.
                if (into.addr.base == .held_pair or from.addr.base == .held_pair) {
                    const pair = switch (into.layout.repr) {
                        .scalar_pair => |pair| pair,
                        else => return b.malformed("a pair kept in registers is assigned to a place that is no pair", .{}),
                    };
                    const first = try b.loadScalar(from.addr, pair.a);
                    const second = try b.loadScalar(from.addr.offset(pair.b_offset), pair.b);
                    try b.storeScalar(first, into.addr, pair.a);
                    return b.storeScalar(second, into.addr.offset(pair.b_offset), pair.b);
                }
                try b.copyBytes(into.addr, from.addr, into.layout.size);
            },
        }
    }

    fn pointeeOf(b: *const Body, ptr: ?schema.TypeId) codegen.Error!schema.TypeId {
        const ty = b.u.typeOf(ptr orelse return b.malformed("the answer to a runtime check is used as a pointer", .{}));
        return switch (ty.kind) {
            .ref => |ref| ref.pointee,
            .raw_ptr => |raw| raw.pointee,
            else => b.unsupported("a dereference of `{f}`", .{b.u.typeLabel(ptr.?)}),
        };
    }

    fn tailOf(b: *const Body, id: schema.TypeId) schema.TypeId {
        var current = id;
        while (true) {
            const fields: []const schema.TypeId = switch (b.u.typeOf(current).kind) {
                .adt => |adt| {
                    if (adt.kind != .@"struct" or adt.variants.len != 1 or adt.variants[0].fields.len == 0) return current;
                    current = adt.variants[0].fields[adt.variants[0].fields.len - 1].ty;
                    continue;
                },
                .tuple => |tuple| tuple.fields,
                else => return current,
            };
            if (fields.len == 0) return current;
            current = fields[fields.len - 1];
        }
    }

    // ---- Places ---------------------------------------------------------------------------------------------------

    fn placeOf(b: *Body, place: *const schema.Place) codegen.Error!Place {
        var current = b.locals[place.local.index()];
        for (place.projection) |*element| current = switch (element.*) {
            .deref => try b.pointeeAt(current),
            .field => |field| try b.fieldOf(current, field.index, field.ty),
            .downcast => |downcast| try b.variantOf(current, downcast.variant),
            .index => |index| at: {
                const array = try b.arrayOf(current);
                const position = try b.scalarIn(try b.readPlace(b.locals[index.local.index()]), .int);
                break :at try b.elementAt(current, array, position.v);
            },
            .constant_index => |c| at: {
                const array = try b.arrayOf(current);
                switch (array.count) {
                    .fixed => |count| {
                        const valid = if (c.from_end) c.offset != 0 and c.offset <= count else c.offset < count;
                        const index = if (c.from_end) count -% c.offset else c.offset;
                        if (valid) break :at .{ .addr = current.addr.offset(index * array.stride), .ty = array.element, .layout = array.layout };
                        // An index out of bounds is behind a bounds check that always panics (see `function.zig`). It
                        // is computed at run time: as a displacement it may not fit in 32 bits.
                        break :at try b.elementAt(current, array, try b.constant(@bitCast(index)));
                    },
                    .carried => |len| {
                        const offset = try b.constant(@bitCast(c.offset));
                        const index = if (c.from_end) try b.arith(.sub, len, offset) else offset;
                        break :at try b.elementAt(current, array, index);
                    },
                }
            },
            .subslice => |part| kept: {
                const array = try b.arrayOf(current);
                const len = switch (array.count) {
                    .carried => |len| len,
                    .fixed => {
                        const sub = @import("../array_subslice.zig").resolve(b.u.source.types, b.u.source.layouts, current.ty, part.from, part.to, part.from_end) catch |err| return switch (err) {
                            error.Malformed => b.malformed("invalid fixed-array subslice bounds or layout", .{}),
                            error.Unsupported => b.unsupported("a fixed-array subslice without an exact result type", .{}),
                        };
                        break :kept .{ .addr = current.addr.offset(sub.offset), .ty = sub.ty, .layout = sub.layout };
                    },
                };
                if (!part.from_end) return b.malformed("a part of a slice whose end is counted from its start", .{});
                const dropped = std.math.add(u64, part.from, part.to) catch {
                    return b.malformed("a part of a slice without {d} and {d} elements", .{ part.from, part.to });
                };
                break :kept .{
                    .addr = current.addr.offset(part.from * array.stride),
                    .ty = current.ty,
                    .layout = current.layout,
                    .extra = try b.arith(.sub, len, try b.constant(@bitCast(dropped))),
                };
            },
            else => |*other| return b.unsupported("a place through `{s}`", .{@tagName(other.*)}),
        };
        return current;
    }

    fn pointeeAt(b: *Body, ptr: Place) codegen.Error!Place {
        const target = try b.pointeeOf(ptr.ty);
        const layout = try b.laidOut(target, "a place");
        const name = b.u.typeLabel(target);
        switch (try b.readPlace(ptr)) {
            .scalar => |thin| {
                if (thin.kind.primitive != .pointer) return b.malformed("a dereference of a `{s}`", .{@tagName(thin.kind.primitive)});
                if (function.unsized(layout)) return b.unsupported("a place of the type `{f}`, whose size nothing here knows", .{name});
                return .{ .addr = .{ .base = .{ .vreg = thin.v } }, .ty = target, .layout = layout };
            },
            .memory => |wide| {
                const pair = switch (wide.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return b.malformed("a dereference of a value that is no pointer", .{}),
                };
                if (!function.unsized(layout)) return b.malformed("a wide pointer to `{f}`, which has a size", .{name});
                switch (b.u.typeOf(b.tailOf(target)).kind) {
                    .slice, .str, .dynamic => {},
                    else => return b.unsupported("a place of the type `{f}`", .{name}),
                }
                const address, const carried = try b.loadPair(wide.addr, pair);
                return .{ .addr = .{ .base = .{ .vreg = address.v } }, .ty = target, .layout = layout, .extra = carried.v };
            },
            .nothing => return b.malformed("a dereference of a value without a size", .{}),
        }
    }

    fn fieldOf(b: *Body, parent: Place, index: u32, ty: schema.TypeId) codegen.Error!Place {
        const layout = try b.laidOut(ty, "a field");
        const offset = try b.fieldOffset(parent, index);
        if (function.unsized(layout)) {
            const extra = parent.extra orelse return b.malformed("an unsized field of a value that has a size", .{});
            // Where a trait object starts after other fields depends on its alignment, which only its vtable knows: the
            // offset is rounded up to it, clamped to the packing of the parent, as rustc does it.
            if (offset != 0 and b.u.typeOf(b.tailOf(ty)).kind == .dynamic) {
                _, var alignment = try b.sizeAndAlign(ty, extra);
                const pack: ?u64 = switch (b.u.typeOf(parent.ty).kind) {
                    .adt => |adt| adt.pack,
                    else => null,
                };
                if (pack) |packed_to| alignment = try b.pick(.ult, alignment, try b.constant(@intCast(packed_to)));
                const raised = try b.arithImm(.add, alignment, @intCast(offset));
                const start = try b.arith(.@"and", try b.arithImm(.sub, raised, 1), try b.arith(.sub, try b.constant(0), alignment));
                const address = try b.arith(.add, try b.pointer(parent.addr), start);
                return .{ .addr = .{ .base = .{ .vreg = address } }, .ty = ty, .layout = layout, .extra = extra };
            }
            return .{ .addr = parent.addr.offset(offset), .ty = ty, .layout = layout, .extra = extra };
        }
        if (offset > parent.layout.size or parent.layout.size - offset < layout.size) return b.malformed("a field that does not fit into its value", .{});
        return .{ .addr = parent.addr.offset(offset), .ty = ty, .layout = layout };
    }

    /// Whether the place is seen as a variant no value of its enum is of (`function.absent`).
    fn absent(place: Place) bool {
        const variant = place.variant orelse return false;
        return switch (place.layout.variants) {
            .single => |single| single.index != variant,
            .multiple => false,
            .empty => true,
        };
    }

    fn fieldOffset(b: *const Body, parent: Place, index: u32) codegen.Error!u64 {
        const name = b.u.typeLabel(parent.ty);
        // The fields of a variant that cannot exist hold nothing, and rustc puts them where the value starts.
        if (absent(parent)) return 0;
        const offsets = switch (parent.layout.variants) {
            .single => switch (parent.layout.fields) {
                .arbitrary => |fields| return if (index < fields.offsets.len) fields.offsets[index] else {
                    return b.malformed("field {d} of a value with {d} fields", .{ index, fields.offsets.len });
                },
                .@"union" => |fields| return if (index < fields.count) 0 else {
                    return b.malformed("field {d} of a union with {d} fields", .{ index, fields.count });
                },
                else => |other| return b.unsupported("a field of a value laid out as `{s}`", .{@tagName(other)}),
            },
            .multiple => |multiple| by_variant: {
                // The layout's own fields are only the tag; of a coroutine, also what it captures, which every state
                // shares and the body reaches without naming a state.
                const variant = parent.variant orelse {
                    if (b.u.typeOf(parent.ty).kind != .coroutine) return b.unsupported("a field of `{f}` that is of none of its variants", .{name});
                    break :by_variant switch (parent.layout.fields) {
                        .arbitrary => |fields| fields.offsets,
                        else => return b.malformed("the coroutine `{f}` is not laid out as a struct", .{name}),
                    };
                };
                if (variant >= multiple.variants.len) return b.malformed("`{f}` has no layout for variant {d}", .{ name, variant });
                break :by_variant multiple.variants[variant].offsets;
            },
            .empty => return b.unsupported("a field of `{f}`, a type without values", .{name}),
        };
        if (index >= offsets.len) return b.malformed("field {d} of a variant with {d} fields", .{ index, offsets.len });
        return offsets[index];
    }

    const Array = struct {
        element: schema.TypeId,
        layout: *const schema.Layout,
        stride: u64,
        count: union(enum) { fixed: u64, carried: VReg },
    };

    fn arrayOf(b: *const Body, place: Place) codegen.Error!Array {
        const ty = b.u.typeOf(place.ty);
        const element, const is_slice = switch (ty.kind) {
            .array => |array| .{ array.elem, false },
            .slice => |slice| .{ slice.elem, true },
            else => return b.unsupported("an element of `{f}`", .{b.u.typeLabel(place.ty)}),
        };
        const shape = switch (place.layout.fields) {
            .array => |array| array,
            else => return b.malformed("`{f}` is not laid out as an array", .{b.u.typeLabel(place.ty)}),
        };
        const layout = try b.sized(element, "an element");
        if (layout.size > shape.stride) return b.malformed("the elements of `{f}` overlap", .{b.u.typeLabel(place.ty)});
        if (is_slice) {
            const len = place.extra orelse return b.malformed("a slice without a length", .{});
            return .{ .element = element, .layout = layout, .stride = shape.stride, .count = .{ .carried = len } };
        }
        return .{ .element = element, .layout = layout, .stride = shape.stride, .count = .{ .fixed = shape.count } };
    }

    fn elementAt(b: *Body, place: Place, array: Array, index: VReg) codegen.Error!Place {
        const start = try b.pointer(place.addr);
        const offset = try b.arithImm(.mul, index, @intCast(array.stride));
        return .{ .addr = .{ .base = .{ .vreg = try b.arith(.add, start, offset) } }, .ty = array.element, .layout = array.layout };
    }

    fn variantOf(b: *const Body, place: Place, variant: u32) codegen.Error!Place {
        const ty = b.u.typeOf(place.ty);
        const count = switch (ty.kind) {
            .adt => |adt| if (adt.kind == .@"enum") adt.variants.len else 0,
            // The state of a coroutine is laid out in variants too: unresumed, returned, panicked, and one per
            // suspension point. Its type does not list them; its layout does.
            .coroutine => switch (place.layout.variants) {
                .multiple => |multiple| multiple.variants.len,
                .single => |single| single.index + 1,
                .empty => 0,
            },
            else => return b.unsupported("a variant of `{f}`", .{b.u.typeLabel(place.ty)}),
        };
        if (variant >= count) return b.malformed("`{f}` has no variant {d}", .{ b.u.typeLabel(place.ty), variant });
        var seen = place;
        seen.variant = variant;
        return seen;
    }

    fn pointerTo(b: *Body, into: Place, place: *const schema.Place) codegen.Error!void {
        const target = try b.placeOf(place);
        const address = try b.pointer(target.addr);
        switch (into.layout.repr) {
            .scalar => |repr| {
                if (target.extra != null) return b.malformed("a thin pointer to a value of an unsized type", .{});
                try b.write(into, .{ .scalar = .{ .v = address, .kind = repr.scalar } });
            },
            .scalar_pair => |pair| {
                const extra = target.extra orelse return b.malformed("a wide pointer to a value of a type with a size", .{});
                try b.storePair(into.addr, pair, .{ .v = address, .kind = pair.a }, .{ .v = extra, .kind = pair.b });
            },
            else => return b.malformed("a pointer that is neither a scalar nor a pair of them", .{}),
        }
    }

    fn lowerMetadata(b: *Body, into: Place, operand: *const schema.Operand) codegen.Error!void {
        switch (try b.read(operand)) {
            .scalar => |p| {
                if (p.kind.primitive != .pointer) return b.malformed("the metadata of a value that is no pointer", .{});
                try b.write(into, .nothing);
            },
            .memory => |p| switch (p.layout.repr) {
                .scalar_pair => |pair| try b.write(into, .{ .scalar = try b.loadScalar(p.addr.offset(pair.b_offset), pair.b) }),
                else => return b.malformed("the metadata of a value that is no pointer", .{}),
            },
            .nothing => return b.malformed("the metadata of a value without a size", .{}),
        }
    }

    // ---- Enums ----------------------------------------------------------------------------------------------------

    fn tagOf(b: *const Body, place: Place, field: u32, tag: schema.Scalar) codegen.Error!Addr {
        const offset = switch (place.layout.fields) {
            .arbitrary => |fields| if (field < fields.offsets.len) fields.offsets[field] else {
                return b.malformed("an enum whose tag is field {d} of {d}", .{ field, fields.offsets.len });
            },
            else => return b.malformed("an enum whose tag is not one of its fields", .{}),
        };
        if (offset > place.layout.size or place.layout.size - offset < try b.scalarBits(tag) / 8) {
            return b.malformed("a tag that does not fit into its enum", .{});
        }
        return place.addr.offset(offset);
    }

    /// The discriminant of the enum in a place (`Function.discriminantOf`, `enums.discriminant`).
    fn discriminantOf(b: *Body, of: Place, to: schema.Scalar) codegen.Error!Value {
        const ty = b.u.typeOf(of.ty);
        if (to.primitive != .int) return b.malformed("a discriminant that is not an integer", .{});
        switch (of.layout.variants) {
            .single => |single| {
                const discr: u128 = switch (ty.kind) {
                    .adt => |adt| if (single.index < adt.variants.len) adt.variants[single.index].discr else {
                        return b.malformed("`{f}` has no variant {d}", .{ b.u.typeLabel(of.ty), single.index });
                    },
                    // rustc defines the discriminant of a type that is no enum as the index of its only variant.
                    else => single.index,
                };
                return .{ .v = try b.constant(try b.truncated(discr, try b.intInfo(to))), .kind = to };
            },
            .multiple => |multiple| {
                if (multiple.tag.primitive == .float) return b.malformed("a tag that is a float", .{});
                const address = try b.tagOf(of, multiple.tag_field, multiple.tag);
                if (isWide(multiple.tag) and multiple.tag_encoding == .direct) {
                    // A direct tag is the discriminant itself. The scalar result has at most 64 bits,
                    // so resizing a 128-bit integer (signed or unsigned) is exactly its low half.
                    _ = try b.intInfo(to);
                    const base, const disp = try b.based(address);
                    const low = b.vreg();
                    try b.load(low, .word, base, disp);
                    return .{ .v = low, .kind = to };
                }
                if (isWide(multiple.tag)) {
                    // A tag of 128 bits in a niche (`Option<NonZero<u128>>`): the distance is taken in both halves.
                    _ = try b.intInfo(to);
                    const niche = multiple.tag_encoding.niche;
                    const distance = try b.wideSub(try b.halves(address), .{
                        try b.constant(@bitCast(@as(u64, @truncate(niche.niche_start)))),
                        try b.constant(@bitCast(@as(u64, @truncate(niche.niche_start >> 64)))),
                    });
                    return b.variantInNiche(niche, distance[0], distance[1], to);
                }
                const tag = try b.loadScalar(address, multiple.tag);
                const tag_info = try b.intInfo(multiple.tag);
                switch (multiple.tag_encoding) {
                    // The tag is the discriminant: the load extended it as its type is signed or not, and the store
                    // into the place takes the width of the discriminant.
                    .direct => return .{ .v = tag.v, .kind = to },
                    .niche => |niche| {
                        // How far the tag is past the first value that stands for a variant, wrapping in the width of
                        // the tag, so that a value before that one ends up above the last as well.
                        const start = try b.constant(@bitCast(@as(u64, @truncate(niche.niche_start))));
                        var distance = try b.arith(.sub, tag.v, start);
                        if (tag_info.bits < 64) distance = try b.extend(distance, .{ .bits = tag_info.bits, .signed = false });
                        return b.variantInNiche(niche, distance, null, to);
                    },
                }
            },
            // No value of the type exists, so the code that reads one is never run.
            .empty => return .{ .v = try b.constant(0), .kind = to },
        }
    }

    /// The discriminant of an enum whose discriminants have 128 bits (`repr(i128)`, `repr(u128)`). Such a `repr` fixes
    /// the size of the tag and rules a niche out, so the tag is the discriminant.
    fn wideDiscriminantOf(b: *Body, of: Place) codegen.Error![2]VReg {
        switch (of.layout.variants) {
            .single => |single| {
                const variants = switch (b.u.typeOf(of.ty).kind) {
                    .adt => |adt| adt.variants,
                    else => return b.malformed("a 128-bit discriminant of a type that is no enum", .{}),
                };
                if (single.index >= variants.len) return b.malformed("`{f}` has no variant {d}", .{ b.u.typeLabel(of.ty), single.index });
                const discr = variants[single.index].discr;
                return b.wideConstant(.{ @bitCast(@as(u64, @truncate(discr))), @bitCast(@as(u64, @truncate(discr >> 64))) });
            },
            .multiple => |multiple| {
                if (!isWide(multiple.tag) or multiple.tag_encoding != .direct) return b.unsupported("a 128-bit discriminant that is not the tag", .{});
                return b.halves(try b.tagOf(of, multiple.tag_field, multiple.tag));
            },
            // No value of the type exists, so the code that reads one is never run.
            .empty => return b.wideConstant(.{ 0, 0 }),
        }
    }

    /// The variant a tag in a niche stands for, from how far the tag is past the first value that stands for a
    /// variant: `distance`, and above it `high` when the tag is wider than a register.
    fn variantInNiche(b: *Body, niche: @FieldType(schema.TagEncoding, "niche"), distance: VReg, high: ?VReg, to: schema.Scalar) codegen.Error!Value {
        if (niche.last_niche_variant < niche.first_niche_variant) return b.malformed("a niche that stands for no variant", .{});
        const last = try b.constant(niche.last_niche_variant - niche.first_niche_variant);
        const result = b.vreg();
        const inside = b.label();
        const join = b.label();
        try b.emit(.{ .@"const" = .{ .dst = result, .imm = niche.untagged_variant } });
        if (high) |above| {
            // The variants are numbered in 32 bits, so a distance with anything in its upper half is past the last.
            const low = b.label();
            try b.goIf(.eq, above, try b.constant(0), low, join);
            try b.bind(low);
        }
        try b.goIf(.ule, distance, last, inside, join);
        try b.bind(inside);
        try b.emit(.{ .arith = .{ .op = .add, .dst = result, .a = distance, .b = try b.constant(niche.first_niche_variant) } });
        try b.goTo(join);
        try b.bind(join);
        return .{ .v = result, .kind = to };
    }

    /// Makes the enum in a place the variant the place is seen as (`Function.setDiscriminant`, `enums.tag`).
    fn setDiscriminant(b: *Body, place: Place) codegen.Error!void {
        const ty = b.u.typeOf(place.ty);
        const variant = place.variant.?;
        const discr: u128 = switch (ty.kind) {
            .adt => |adt| adt.variants[variant].discr,
            // rustc numbers the states of a coroutine by their variants.
            else => variant,
        };
        // No value is of such a variant, so the program is wrong to get here.
        if (absent(place)) return b.abortHere();
        switch (place.layout.variants) {
            .single, .empty => {},
            .multiple => |multiple| {
                const pattern: u128 = switch (multiple.tag_encoding) {
                    .direct => discr,
                    .niche => |niche| stored: {
                        if (variant == niche.untagged_variant) return;
                        if (variant < niche.first_niche_variant or variant > niche.last_niche_variant) {
                            return b.malformed("variant {d} has no value in the niche", .{variant});
                        }
                        break :stored niche.niche_start +% (variant - niche.first_niche_variant);
                    },
                };
                if (multiple.tag.primitive == .float) return b.malformed("a tag that is a float", .{});
                const address = try b.tagOf(place, multiple.tag_field, multiple.tag);
                if (isWide(multiple.tag)) {
                    // The full tag (not just its discriminant's low bits) is stored in the enum.
                    return b.storeHalves(address, .{
                        try b.constant(@bitCast(@as(u64, @truncate(pattern)))),
                        try b.constant(@bitCast(@as(u64, @truncate(pattern >> 64)))),
                    });
                }
                const v = try b.constant(@bitCast(@as(u64, @truncate(pattern))));
                try b.storeScalar(.{ .v = v, .kind = multiple.tag }, address, multiple.tag);
            },
        }
    }

    /// Stops the program in the middle of a block, where the code after it is never reached but still built.
    fn abortHere(b: *Body) codegen.Error!void {
        _ = try b.callC("abort", &.{}, .i64);
    }

    // ---- Aggregates -----------------------------------------------------------------------------------------------

    fn lowerAggregate(b: *Body, into: Place, aggregate: *const @FieldType(schema.Rvalue, "aggregate")) codegen.Error!void {
        const ty = b.u.typeOf(aggregate.ty);
        const operands = aggregate.operands;
        switch (aggregate.kind) {
            .array => {
                const array = try b.arrayOf(into);
                const count = switch (array.count) {
                    .fixed => |count| count,
                    .carried => return b.malformed("a slice where an array belongs", .{}),
                };
                if (operands.len != count) return b.malformed("an array of {d} is built from {d} values", .{ count, operands.len });
                for (operands, 0..) |*operand, index| {
                    const element: Place = .{ .addr = into.addr.offset(index * array.stride), .ty = array.element, .layout = array.layout };
                    try b.write(element, try b.read(operand));
                }
            },
            .tuple => {
                const fields = switch (ty.kind) {
                    .tuple => |tuple| tuple.fields,
                    else => return b.malformed("`{f}` is built as a tuple", .{b.u.typeLabel(aggregate.ty)}),
                };
                if (operands.len != fields.len) return b.malformed("`{f}` is built from {d} values", .{ b.u.typeLabel(aggregate.ty), operands.len });
                for (operands, fields, 0..) |*operand, field, index| try b.write(try b.fieldOf(into, @intCast(index), field), try b.read(operand));
            },
            .adt => |adt| {
                const declared = switch (ty.kind) {
                    .adt => |declared| declared,
                    else => return b.malformed("`{f}` is built as a struct", .{b.u.typeLabel(aggregate.ty)}),
                };
                if (adt.variant >= declared.variants.len) return b.malformed("`{f}` has no variant {d}", .{ b.u.typeLabel(aggregate.ty), adt.variant });
                const fields = declared.variants[adt.variant].fields;
                const is_enum = declared.kind == .@"enum";
                const target = if (is_enum) try b.variantOf(into, adt.variant) else into;
                if (adt.active_field) |active| {
                    if (operands.len != 1 or active >= fields.len) return b.malformed("`{f}` is built from a field it does not have", .{b.u.typeLabel(aggregate.ty)});
                    return b.write(try b.fieldOf(target, active, fields[active].ty), try b.read(&operands[0]));
                }
                if (operands.len != fields.len) return b.malformed("`{f}` is built from {d} values", .{ b.u.typeLabel(aggregate.ty), operands.len });
                for (operands, fields, 0..) |*operand, field, index| try b.write(try b.fieldOf(target, @intCast(index), field.ty), try b.read(operand));
                // After the fields: in a niche the tag is the field of another variant, and the tag has to stay.
                if (is_enum) try b.setDiscriminant(target);
            },
            .raw_ptr => {
                if (operands.len != 2) return b.malformed("a pointer is built from {d} values", .{operands.len});
                const address = try b.scalarOf(&operands[0], .pointer);
                const carried = try b.read(&operands[1]);
                switch (into.layout.repr) {
                    .scalar => |repr| {
                        if (carried != .nothing) return b.malformed("a thin pointer is built with metadata", .{});
                        try b.write(into, .{ .scalar = .{ .v = address.v, .kind = repr.scalar } });
                    },
                    .scalar_pair => |pair| try b.storePair(into.addr, pair, .{ .v = address.v, .kind = pair.a }, try b.scalarIn(carried, null)),
                    else => return b.malformed("a pointer that is neither a scalar nor a pair of them", .{}),
                }
            },
            .closure => {
                const captures = switch (into.layout.fields) {
                    .arbitrary => |fields| fields.offsets.len,
                    else => return b.malformed("the closure `{f}` is not laid out as a struct", .{b.u.typeLabel(aggregate.ty)}),
                };
                if (operands.len != captures) return b.malformed("`{f}` is built from {d} values", .{ b.u.typeLabel(aggregate.ty), operands.len });
                for (operands, 0..) |*operand, index| {
                    const captured = try b.typed(operand);
                    const field = captured.ty orelse return b.malformed("a closure captures the answer to a runtime check", .{});
                    try b.write(try b.fieldOf(into, @intCast(index), field), captured.read);
                }
            },
            // A coroutine is built in its first state, unresumed, from what it captures: those are the fields of the
            // coroutine as a whole, which every state shares (`codegen_rvalue` in rustc's backends).
            .coroutine => {
                for (operands, 0..) |*operand, index| {
                    const captured = try b.typed(operand);
                    const field = captured.ty orelse return b.malformed("a coroutine captures the answer to a runtime check", .{});
                    try b.write(try b.fieldOf(into, @intCast(index), field), captured.read);
                }
                try b.setDiscriminant(try b.variantOf(into, unresumed));
            },
            else => |other| return b.unsupported("a value built as `{s}`", .{@tagName(other)}),
        }
    }

    /// Writes one value into every element of an array, in a loop whose index lives in a slot.
    fn lowerRepeat(b: *Body, into: Place, operand: *const schema.Operand, count: u64) codegen.Error!void {
        const array = try b.arrayOf(into);
        const declared = switch (array.count) {
            .fixed => |n| n,
            .carried => return b.malformed("a slice where an array belongs", .{}),
        };
        if (declared != count) return b.malformed("an array of {d} is filled with {d} values", .{ declared, count });
        const value = try b.read(operand);
        if (count == 0 or array.layout.size == 0) return;
        // The value is read once, before the loop: the registers it is in are defined only here.
        const index_slot = try b.slot(word, word);
        try b.storeScalar(.{ .v = try b.constant(0), .kind = usize_kind }, index_slot, usize_kind);
        const loop = b.label();
        const done = b.label();
        try b.goTo(loop);
        try b.bind(loop);
        const index = try b.loadScalar(index_slot, usize_kind);
        try b.write(try b.elementAt(into, array, index.v), value);
        const next = try b.arithImm(.add, index.v, 1);
        try b.storeScalar(.{ .v = next, .kind = usize_kind }, index_slot, usize_kind);
        const limit = try b.constant(@bitCast(count));
        try b.goIf(.ult, next, limit, loop, done);
        try b.bind(done);
    }

    // ---- Terminators ----------------------------------------------------------------------------------------------

    fn jump(b: *Body, target: schema.BlockId) codegen.Error!void {
        try b.goTo(b.blockRef(target));
    }

    /// The jump target of a block of the body being lowered: of the function's own, or of a callee's in its frame.
    fn blockRef(b: *const Body, target: schema.BlockId) u32 {
        return blockRefAt(b, target.index());
    }

    fn blockRefAt(b: *const Body, index: usize) u32 {
        const frame = b.frame orelse return Ref.of(.block, index);
        return Ref.of(.label, frame.first_label + index);
    }

    fn lowerTerminator(b: *Body, terminator: *const schema.Terminator) codegen.Error!void {
        switch (terminator.kind) {
            .goto => |goto| try b.jump(goto.target),
            .switch_int => |*switch_int| {
                if (function.decided(b.u.source, &b.mir.blocks[b.at.?.block])) |only| return b.jump(only);
                if (b.fused) |c| {
                    b.fused = null;
                    const branch = switch_int.branches[0];
                    const target = b.blockRef(branch.target);
                    const otherwise = b.blockRef(switch_int.otherwise);
                    return if (branch.value == 0) b.goIf(c.cond, c.x, c.y, otherwise, target) else b.goIf(c.cond, c.x, c.y, target, otherwise);
                }
                const discr_read = try b.read(&switch_int.discr);
                if (try b.wideIn(discr_read)) |wide| {
                    const lo, const hi = wide.halves;
                    for (switch_int.branches) |branch| {
                        const low_matches = b.label();
                        const next = b.label();
                        const want_lo = try b.constant(@bitCast(@as(u64, @truncate(branch.value))));
                        try b.goIf(.eq, lo, want_lo, low_matches, next);
                        try b.bind(low_matches);
                        const want_hi = try b.constant(@bitCast(@as(u64, @truncate(branch.value >> 64))));
                        try b.goIf(.eq, hi, want_hi, b.blockRef(branch.target), next);
                        try b.bind(next);
                    }
                    return b.jump(switch_int.otherwise);
                }
                const discr = try b.scalarIn(discr_read, null);
                switch (discr.kind.primitive) {
                    .bool, .int => {},
                    else => return b.malformed("a switch on a value that is neither an integer nor a boolean", .{}),
                }
                const info = try b.intInfo(discr.kind);
                // zjit has no jump table: a chain of comparisons, against values extended as the load extended the
                // discriminant.
                for (switch_int.branches) |branch| {
                    const value = try b.constant(try b.truncated(branch.value, info));
                    const next = b.label();
                    try b.goIf(.eq, discr.v, value, b.blockRef(branch.target), next);
                    try b.bind(next);
                }
                try b.jump(switch_int.otherwise);
            },
            .@"return" => if (b.frame) |frame| {
                try b.write(frame.destination, try b.readPlace(b.locals[0]));
                try b.goTo(frame.after);
            } else try b.lowerReturn(),
            // The program is wrong to get here; stopping it is one of the things it may then do.
            .@"unreachable" => try b.trap(),
            .assert => |*assert| try b.lowerAssert(assert),
            .drop => |*drop| try b.lowerDrop(drop),
            .call => |*call| try b.lowerCall(call),
            // What the landing pad in front of this path caught goes on to the caller.
            .@"resume" => {
                const caught = try b.loadScalar(try b.caughtSlot(), usize_kind);
                _ = try b.callC("_Unwind_Resume", &.{caught.v}, .i64);
                try b.deadEnd();
            },
            .abort => |abort| {
                try b.callScalars(.{ .symbol = abort.panic }, &.{}, .@"unreachable");
                try b.deadEnd();
            },
            .inline_asm => |*inline_asm| try b.lowerBareAsm(inline_asm),
        }
    }

    /// A comment-only block: its tied outputs take their inputs unchanged. A pure, nomem one needs nothing more. Any
    /// other is a compiler barrier, as `compiler_fence(SeqCst)` is: the call of the same single-thread fence helper,
    /// which no memory access moves across, between the reads of the inputs and the writes of the outputs.
    fn lowerBareAsm(b: *Body, inline_asm: *const @FieldType(schema.TerminatorKind, "inline_asm")) codegen.Error!void {
        if (!inline_asm.instruction_free) return b.unsupported("the terminator `inline_asm` with instructions", .{});
        if (!inline_asm.can_elide and !atomics.enabled) return b.unsupported("an inline assembly optimization barrier", .{});
        const target = inline_asm.destination orelse return b.unsupported("inline assembly that does not return", .{});
        const values = try b.u.arena.alloc(Read, inline_asm.operands.len);
        // Every input is read before any output is written: an output may be the place of another operand's input.
        for (inline_asm.operands, values) |*operand, *value| {
            const input = operand.in_value orelse {
                if (operand.out_place != null) return b.unsupported("an output of inline assembly without an input", .{});
                value.* = .nothing;
                continue;
            };
            value.* = switch (try b.read(&input)) {
                .memory => |from| copied: {
                    const copy: Place = .{ .addr = try b.slot(from.layout.size, from.layout.@"align"), .ty = from.ty, .layout = from.layout };
                    try b.write(copy, .{ .memory = from });
                    break :copied .{ .memory = copy };
                },
                else => |value_read| value_read,
            };
        }
        if (!inline_asm.can_elide) try b.compilerFence();
        for (inline_asm.operands, values) |*operand, value| {
            const place = operand.out_place orelse continue;
            const into = try b.placeOf(&place);
            const same = switch (value) {
                .scalar => |scalar| into.layout.repr == .scalar and std.meta.eql(scalar.kind.primitive, into.layout.repr.scalar.scalar.primitive),
                .memory => |from| from.layout.size == into.layout.size and from.layout.repr != .scalar and into.layout.repr != .scalar or
                    from.layout.repr == .scalar and into.layout.repr == .scalar and std.meta.eql(from.layout.repr.scalar.scalar.primitive, into.layout.repr.scalar.scalar.primitive),
                .nothing => into.layout.size == 0,
            };
            if (!same) return b.unsupported("inline assembly whose output is not of its input's kind", .{});
            try b.write(into, value);
        }
        try b.jump(target);
    }

    fn lowerReturn(b: *Body) codegen.Error!void {
        const result = b.locals[0];
        switch (b.ret) {
            .ignore => try b.emit(.{ .ret = try b.constant(0) }),
            // The result is where the caller wants it, and the pointer to it goes back, as System V asks.
            .indirect => try b.emit(.{ .ret = b.ret_pointer.? }),
            .direct => |kind| {
                const value = try b.scalarIn(try b.readPlace(result), null);
                if (!std.meta.eql(value.kind.primitive, kind.primitive)) {
                    return b.malformed("a function returns a value of another kind than its ABI names", .{});
                }
                try b.emit(.{ .ret = value.v });
            },
            .vector => |v| try b.emit(.{ .ret = try b.loadVector(result, v) }),
            .cast => |cast| {
                const regs = try b.toCast((try b.asMemory(result)).addr, cast, result.layout.size);
                if (regs.len == 2) try b.emit(.{ .ret2 = .{ .a = regs[0], .b = regs[1] } }) else try b.emit(.{ .ret = regs[0] });
            },
            .pair => |pair| {
                const first, const second = try b.loadPair(result.addr, pair);
                try b.emit(.{ .ret2 = .{ .a = first.v, .b = second.v } });
            },
            .wide => {
                const lo, const hi = try b.halves(result.addr);
                try b.emit(.{ .ret2 = .{ .a = lo, .b = hi } });
            },
        }
    }

    /// The location a call passes to a callee that asks where it is called from (`Function.locationOf`).
    fn locationOf(b: *Body, location: *const schema.CallerLocation) codegen.Error!VReg {
        switch (location.*) {
            .inherited => {
                const kept = b.location_slot orelse return b.malformed("a call passes on a caller's location the function is not given", .{});
                const base, const disp = try b.based(kept);
                const v = b.vreg();
                try b.load(v, .word, base, disp);
                return v;
            },
            .@"const" => |c| {
                const operand: schema.Operand = .{ .constant = c };
                return (try b.scalarOf(&operand, .pointer)).v;
            },
        }
    }

    /// A function the compiler calls on its own: by its symbol, or through a vtable, by its address and ABI.
    const Scalars = union(enum) {
        symbol: schema.SymbolId,
        address: struct { v: VReg, fn_abi: *const schema.FnAbi },
    };

    /// Calls a function the compiler calls on its own, a panic function or drop glue, which takes integer scalars and
    /// returns nothing (`Function.callWithScalars`).
    fn callScalars(b: *Body, callee: Scalars, args: []const VReg, unwind: schema.UnwindAction) codegen.Error!void {
        const fn_abi = switch (callee) {
            .symbol => |symbol| try b.u.abiOf(symbol),
            .address => |address| address.fn_abi,
        };
        try b.callable(fn_abi, false);
        if (try b.classify(&fn_abi.ret) != .ignore) return b.malformed("a function the compiler calls returns a value", .{});
        var count: usize = 0;
        for (fn_abi.args) |*arg| count += switch (try b.classify(arg)) {
            .ignore => 0,
            .direct => |kind| if (isFloat(kind)) return b.malformed("a function the compiler calls takes a float", .{}) else 1,
            .pair => |pair| if (isFloat(pair.a) or isFloat(pair.b)) return b.malformed("a function the compiler calls takes a float", .{}) else 2,
            // The source of an invalid enum, as a `u128`, in two registers; the caller gives both halves.
            .wide => if (b.wideNeedsPadding(count) orelse true) return b.unsupported("a 128-bit integer passed to a function the compiler calls after an odd register", .{}) else 2,
            .cast, .indirect, .vector => return b.malformed("a function the compiler calls takes a value that is not a scalar", .{}),
        };
        if (count != args.len) return b.malformed("the compiler passes {d} values to an ABI of {d}", .{ args.len, count });
        const pad = try b.padFor(fn_abi, unwind);
        const target: Target = switch (callee) {
            .symbol => |symbol| name: {
                _ = try b.u.symbolOf(symbol);
                break :name .{ .name = b.u.source.symbols[symbol.index()].name };
            },
            .address => |address| .{ .address = address.v },
        };
        _ = try b.emitCall(target, args, .{ .pad = pad });
    }

    /// A failed assertion is a panic: a call of the function rustc has for the message, which does not return.
    fn lowerAssert(b: *Body, assert: *const @FieldType(schema.TerminatorKind, "assert")) codegen.Error!void {
        if (!function.checked(b.u.source, assert)) return b.jump(assert.target);
        const failed = b.label();
        const passed = b.blockRef(assert.target);
        if (b.fused) |c| {
            b.fused = null;
            if (assert.expected) try b.goIf(c.cond, c.x, c.y, passed, failed) else try b.goIf(c.cond, c.x, c.y, failed, passed);
        } else {
            const cond = try b.scalarOf(&assert.cond, .bool);
            const zero = try b.constant(0);
            try b.goIf(if (assert.expected) .ne else .eq, cond.v, zero, passed, failed);
        }
        try b.bind(failed);
        var args: std.ArrayList(VReg) = .empty;
        switch (assert.msg) {
            .bounds_check => |*check| {
                try args.append(b.u.arena, (try b.scalarOf(&check.index, .int)).v);
                try args.append(b.u.arena, (try b.scalarOf(&check.len, .int)).v);
            },
            .misaligned_pointer_dereference => |*misaligned| {
                try args.append(b.u.arena, (try b.scalarOf(&misaligned.required, .int)).v);
                try args.append(b.u.arena, (try b.scalarOf(&misaligned.found, .int)).v);
            },
            // rustc widens the value to a `u128`, which is two halves in memory.
            .invalid_enum_construction => |*invalid| {
                const value = try b.read(&invalid.operand);
                if (try b.wideIn(value)) |wide| try args.appendSlice(b.u.arena, &wide.halves) else try args.append(b.u.arena, (try b.scalarIn(value, .int)).v);
            },
            else => {},
        }
        try args.append(b.u.arena, try b.locationOf(&assert.caller_location));
        try b.callScalars(.{ .symbol = assert.panic }, args.items, assert.unwind);
        try b.deadEnd();
    }

    /// Runs the drop glue of the value in a place, if its type has any.
    fn lowerDrop(b: *Body, drop: *const @FieldType(schema.TerminatorKind, "drop")) codegen.Error!void {
        switch (drop.glue) {
            .none => {},
            .direct => |direct| {
                const place = try b.placeOf(&drop.place);
                const address = try b.pointer(place.addr);
                // The glue takes a pointer to the value, a wide one where the type has no size of its own.
                if (place.extra) |extra| {
                    try b.callScalars(.{ .symbol = direct.symbol }, &.{ address, extra }, drop.unwind);
                } else try b.callScalars(.{ .symbol = direct.symbol }, &.{address}, drop.unwind);
            },
            // Which type is behind a trait object is known when the program runs, and its vtable starts with the
            // glue of that type, or a null pointer for a type with nothing to drop.
            .virtual => |virtual| {
                const place = try b.placeOf(&drop.place);
                const vtable = place.extra orelse return b.malformed("a value is dropped through a vtable its pointer does not carry", .{});
                const address = try b.pointer(place.addr);
                const glue = b.vreg();
                try b.load(glue, .word, vtable, 0);
                const zero = try b.constant(0);
                const dropping = b.label();
                try b.goIf(.eq, glue, zero, b.blockRef(drop.target), dropping);
                try b.bind(dropping);
                try b.callScalars(.{ .address = .{ .v = glue, .fn_abi = &b.u.source.fn_abis[virtual.abi.index()] } }, &.{address}, drop.unwind);
            },
        }
        try b.jump(drop.target);
    }

    // ---- Calls ----------------------------------------------------------------------------------------------------

    /// One value a call passes.
    const Passing = struct {
        value: Read,
        /// Whether the caller is done with the value, which is what a moved operand says.
        given_up: bool,
    };

    /// The registers a call passes, with the type of each.
    const Args = struct {
        regs: std.ArrayList(VReg) = .empty,
        tys: std.ArrayList(Ty) = .empty,
        /// Exact direct scalar stack layout, or a legacy ABI shape.
        shapes: std.ArrayList(ArgShape) = .empty,
        /// Integer argument registers taken before the first of `regs`: the result pointer on x86-64.
        gp_before: usize = 0,

        fn add(a: *Args, arena: std.mem.Allocator, v: VReg, t: Ty) codegen.Error!void {
            return a.addOf(arena, v, t, .{});
        }

        fn addOf(a: *Args, arena: std.mem.Allocator, v: VReg, t: Ty, shape: ArgShape) codegen.Error!void {
            try a.regs.append(arena, v);
            try a.tys.append(arena, t);
            try a.shapes.append(arena, shape);
        }
    };

    fn lowerCall(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!void {
        const u = b.u;
        if (call.callee == .intrinsic and call.callee.intrinsic.fallback != null) {
            if (try b.lowerWithoutFallback(call, &call.callee.intrinsic)) return;
        }
        if (b.inlinable(call)) |callee| return b.lowerInlined(call, callee);
        const fn_abi = function.calledThrough(u.source, call) orelse switch (call.callee) {
            .intrinsic => |*intrinsic| return b.lowerIntrinsic(call, intrinsic),
            .llvm_intrinsic => |intrinsic| return b.lowerLlvmIntrinsic(call, intrinsic.name),
            else => return b.malformed("a call without an ABI", .{}),
        };
        // Only the ordinary direct-call entry may use the narrow Darwin variadic exception.
        // Definitions, compiler-generated scalar calls and all other ABIs retain callable's refusal.
        const darwin_variadic = call.callee == .direct and !call.rust_call and call.caller_location == null and b.directDarwinVariadic(fn_abi);
        if (!darwin_variadic) try b.callable(fn_abi, false);
        const unnamed_stack = darwin_variadic and fn_abi.fixed_count < fn_abi.args.len;

        var passing: std.ArrayList(Passing) = .empty;
        if (call.rust_call and call.args.len == 0) return b.malformed("a `rust-call` call without the tuple of its arguments", .{});
        const whole = call.args[0 .. call.args.len - @intFromBool(call.rust_call)];
        // A trait object passed by value to a method called through its vtable (`Box<dyn FnOnce()>` calling the
        // closure in it): the place has no size of its own, and the method is passed its address alone.
        const unsized_receiver = try b.unsizedReceiver(call);
        for (whole, 0..) |*operand, index| {
            const value: Read = if (index == 0 and unsized_receiver != null) .nothing else try b.read(operand);
            try passing.append(u.arena, .{ .value = value, .given_up = operand.* == .move });
        }
        if (call.rust_call) try b.spread(&passing, &call.args[whole.len]);
        if (fn_abi.args.len != passing.items.len + @intFromBool(call.caller_location != null)) {
            return b.malformed("a call passes {d} arguments to an ABI of {d}", .{ passing.items.len, fn_abi.args.len });
        }

        const destination = try b.placeOf(&call.destination);
        const returned = try b.classify(&fn_abi.ret);
        if (returned != .ignore and u.layoutOf(fn_abi.ret.layout).size != destination.layout.size) {
            return b.malformed("a call returns a value of another size than its destination", .{});
        }
        var options: CallOptions = .{};
        var args: Args = .{};
        // Where the callee writes a result it returns in memory (`sret`): the destination itself, which is aligned
        // for it, unless the call does not return and has no destination worth the name.
        switch (returned) {
            .ignore => {},
            .direct => |kind| options.ret = try b.tyOf(kind),
            .vector => |v| options.ret = v.ty,
            .wide => options.ret2 = .i64,
            .indirect => {
                const memory = if (call.target != null) destination.addr else try b.slot(destination.layout.size, destination.layout.@"align");
                options.sret = try b.pointer(memory);
                if (u.module.target.arch == .x86_64) args.gp_before = 1;
            },
            .pair => |pair| {
                options.ret = try b.tyOf(pair.a);
                options.ret2 = try b.tyOf(pair.b);
            },
            .cast => |cast| {
                options.ret = cast.ty;
                options.ret2 = try b.secondOfCast(cast);
            },
        }

        // How many of the arguments the callee itself has taken care of.
        var taken: usize = 0;
        const target: Target = switch (call.callee) {
            .direct => |direct| name: {
                _ = try u.symbolOf(direct.symbol);
                break :name .{ .name = u.source.symbols[direct.symbol.index()].name };
            },
            // The body rustc has for an intrinsic a backend may leave alone does what the intrinsic does.
            .intrinsic => |intrinsic| name: {
                _ = try u.symbolOf(intrinsic.fallback.?);
                break :name .{ .name = u.source.symbols[intrinsic.fallback.?.index()].name };
            },
            .llvm_intrinsic => |intrinsic| return b.unsupported("the LLVM intrinsic `{s}`", .{intrinsic.name}),
            .indirect => .{ .address = (try b.scalarOf(&call.func, .pointer)).v },
            .virtual => |virtual| method: {
                if (passing.items.len == 0) return b.malformed("a call through a vtable without a receiver", .{});
                const data: VReg, const vtable: VReg = if (unsized_receiver) |receiver| .{
                    try b.pointer(receiver.addr),
                    receiver.extra.?,
                } else receiver: {
                    const receiver = switch (passing.items[0].value) {
                        .memory => |receiver| receiver,
                        else => return b.malformed("a call through a vtable with a receiver that is no wide pointer", .{}),
                    };
                    const pair = switch (receiver.layout.repr) {
                        .scalar_pair => |pair| pair,
                        // A trait object passed by value.
                        else => return b.unsupported("a call through a vtable with a receiver that is not a pointer", .{}),
                    };
                    const data, const vtable = try b.loadPair(receiver.addr, pair);
                    if (data.kind.primitive != .pointer) return b.malformed("a receiver whose address is not a pointer", .{});
                    break :receiver .{ data.v, vtable.v };
                };
                // The method takes the address alone: which type is behind it is settled by the vtable it came from.
                const first = try b.classify(&fn_abi.args[0]);
                if (first != .direct or first.direct.primitive != .pointer) return b.malformed("a method called through a vtable does not take a pointer", .{});
                try args.add(u.arena, data, .i64);
                taken = 1;
                const entry = b.vreg();
                const disp = std.math.cast(i32, virtual.index * word) orelse return b.malformed("a vtable entry beyond any vtable", .{});
                try b.load(entry, .word, vtable, disp);
                break :method .{ .address = entry };
            },
        };

        for (fn_abi.args[taken..passing.items.len], passing.items[taken..], taken..) |*arg, value, index| {
            if (unnamed_stack and index == fn_abi.fixed_count) {
                // The named GP values were passed in their exact positions. Fill only the remaining
                // registers, which the variadic callee does not use to retrieve unnamed arguments.
                if (args.regs.items.len != fn_abi.fixed_count) return b.malformed("a Darwin variadic argument with unexpected register count", .{});
                while (args.regs.items.len < gp_arg_regs_aarch64) try args.add(u.arena, try b.constant(0), .i64);
            }
            if (unnamed_stack and index >= fn_abi.fixed_count) {
                // Each promoted unnamed scalar has an eight-byte stack slot even for i32. Its
                // lower 32 bits are what va_arg(int/unsigned int) reads. This special case does
                // never emits the named packed metadata for these slots.
                const kind = b.u.layoutOf(arg.layout).repr.scalar.scalar;
                const passed = try b.scalarIn(value.value, null);
                if (!std.meta.eql(passed.kind.primitive, kind.primitive)) return b.malformed("a variadic argument of another kind than its ABI names", .{});
                try args.add(u.arena, passed.v, .i64);
            } else try b.passArgument(&args, arg, value, fn_abi.conv);
        }
        if (call.caller_location) |*location| {
            const arg = &fn_abi.args[passing.items.len];
            const passed = try b.classify(arg);
            if (passed != .direct or passed.direct.primitive != .pointer) return b.malformed("the location of a caller is not passed as a pointer", .{});
            try args.add(u.arena, try b.locationOf(location), .i64);
        }
        const vector_call = options.ret.isVector() or for (args.tys.items) |t| {
            if (t.isVector()) break true;
        } else false;
        if (vector_call) {
            if (fn_abi.conv != .rust and fn_abi.conv != .c) return b.unsupported("a vector ABI call of a calling convention other than C and Rust", .{});
            b.func.vector_abi = true;
        }
        options.arg_abi = try b.stackMetas(args.tys.items, args.shapes.items, false);

        options.pad = try b.padFor(fn_abi, call.unwind);
        // The call is on the line that names the callee, which need not be the line a chain of method calls begins
        // on. What was built for the arguments is the work of the expression as a whole.
        try b.locate(call.fn_span, b.mir.blocks[b.at.?.block].terminator.scope);
        const result = try b.emitCall(target, args.regs.items, options);
        const next = call.target orelse return b.deadEnd();
        switch (returned) {
            .ignore => {},
            .direct => |kind| try b.write(destination, .{ .scalar = .{ .v = result[0], .kind = kind } }),
            .vector => |v| try b.storeVector(destination, v, result[0]),
            .pair => |pair| try b.storePair(destination.addr, pair, .{ .v = result[0], .kind = pair.a }, .{ .v = result[1], .kind = pair.b }),
            .cast => |cast| {
                const memory = if (destination.addr.base == .held) try b.local(destination.ty) else destination;
                try b.fromCast(result[0], cast, memory.addr, destination.layout.size);
                if (destination.addr.base == .held) try b.write(destination, try b.readPlace(memory));
            },
            .wide => try b.storeHalves(destination.addr, result),
            .indirect => {},
        }
        try b.jump(next);
    }

    /// The receiver of a call through a vtable when it is a trait object itself, passed by value, rather than a
    /// pointer to one (`Function.unsizedReceiver`).
    fn unsizedReceiver(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!?Place {
        if (call.callee != .virtual or call.args.len == 0) return null;
        const place = switch (call.args[0]) {
            .copy, .move => |*place| try b.placeOf(place),
            else => return null,
        };
        if (!function.unsized(place.layout)) return null;
        if (b.u.typeOf(b.tailOf(place.ty)).kind != .dynamic or place.extra == null) {
            return b.unsupported("passing a value of the unsized type `{f}`", .{b.u.typeLabel(place.ty)});
        }
        return place;
    }

    /// Appends the fields of the tuple a `rust-call` call ends with: its callee takes them as arguments of their own.
    fn spread(b: *Body, passing: *std.ArrayList(Passing), operand: *const schema.Operand) codegen.Error!void {
        const tuple = try b.typed(operand);
        const id = tuple.ty orelse return b.malformed("a `rust-call` call ends with the answer to a runtime check", .{});
        const fields = switch (b.u.typeOf(id).kind) {
            .tuple => |declared| declared.fields,
            else => return b.malformed("a `rust-call` call ends with `{f}`, which is not a tuple", .{b.u.typeLabel(id)}),
        };
        const whole: ?Place = switch (tuple.read) {
            .nothing => null,
            .memory => |in| in,
            // The fields are found by their offsets, which a value in a register does not have.
            .scalar => in_memory: {
                const kept = try b.local(id);
                try b.write(kept, tuple.read);
                break :in_memory kept;
            },
        };
        for (fields, 0..) |field, index| {
            const value: Read = if (whole) |place| try b.readPlace(try b.fieldOf(place, @intCast(index), field)) else .nothing;
            try passing.append(b.u.arena, .{ .value = value, .given_up = false });
        }
    }

    /// Appends what a call passes for one argument, in the form its pass mode asks for.
    fn passArgument(b: *Body, args: *Args, arg: *const schema.ArgAbi, passing: Passing, conv: schema.CallConv) codegen.Error!void {
        const arena = b.u.arena;
        const layout = b.u.layoutOf(arg.layout);
        switch (try b.classify(arg)) {
            .ignore => {},
            .direct => |kind| {
                const passed = try b.scalarIn(passing.value, null);
                if (!std.meta.eql(passed.kind.primitive, kind.primitive)) {
                    return b.malformed("a call passes a value of another kind than its ABI names", .{});
                }
                try args.addOf(arena, passed.v, try b.tyOf(kind), b.directShape(arg, kind));
            },
            .vector => |v| {
                const place = try b.inMemory(passing.value, arg, layout.@"align");
                try args.add(arena, try b.loadVector(place, v), v.ty);
            },
            .pair => |pair| {
                const place = try b.inMemory(passing.value, arg, layout.@"align");
                if (b.wideRustPairArg(pair, conv)) {
                    try b.wideRustPairFits(pair, args.gp_before + gpCount(args.tys.items));
                    for ([2]schema.Scalar{ pair.a, pair.b }, [2]u64{ 0, pair.b_offset }) |half, offset| {
                        const at = place.addr.offset(offset);
                        if (isWide(half)) {
                            try b.passWide(args, at);
                        } else try args.addOf(arena, (try b.loadScalar(at, half)).v, try b.tyOf(half), pairHalfShape(half));
                    }
                } else {
                    const first, const second = try b.loadPair(place.addr, pair);
                    try args.addOf(arena, first.v, try b.tyOf(pair.a), pairHalfShape(pair.a));
                    try args.addOf(arena, second.v, try b.tyOf(pair.b), pairHalfShape(pair.b));
                }
            },
            .cast => |cast| {
                const place = try b.inMemory(passing.value, arg, layout.@"align");
                const regs = try b.toCast(place.addr, cast, layout.size);
                // Nothing reads what is passed in the registers left unused, so any value of the kind will do.
                for (0..try b.castPadding(args.gp_before, args.tys.items, cast)) |_| try args.add(arena, regs[0], cast.ty);
                for (regs) |reg| try args.addOf(arena, reg, cast.ty, castShape(cast));
            },
            .wide => {
                const place = try b.inMemory(passing.value, arg, layout.@"align");
                try b.passWide(args, place.addr);
            },
            .indirect => |alignment| {
                const required = @max(alignment, layout.@"align");
                const value = passing.value;
                // The callee may change the memory it is given. A moved value is given up, so its own memory will do
                // when it is aligned enough; a copied one or a constant has to stay as it is, and is copied.
                const own = passing.given_up and value == .memory and value.memory.layout.@"align" >= required;
                const place = if (own) try b.inMemory(value, arg, required) else try b.copied(value, arg, required);
                try args.add(arena, try b.pointer(place.addr), .i64);
            },
        }
    }

    /// Appends the halves of a 128-bit integer, after what aligns it.
    fn passWide(b: *Body, args: *Args, from: Addr) codegen.Error!void {
        const arena = b.u.arena;
        for (0..try b.widePadding(args.gp_before, args.tys.items, args.shapes.items)) |_| try args.add(arena, try b.constant(0), .i64);
        for (try b.halves(from)) |half| try args.add(arena, half, .i64);
    }

    /// A value where a pass mode needs it, in memory: where it already is, or in new memory if it is not in any.
    fn inMemory(b: *Body, value: Read, arg: *const schema.ArgAbi, alignment: u64) codegen.Error!Place {
        switch (value) {
            .memory => |place| {
                if (place.layout.size != b.u.layoutOf(arg.layout).size) {
                    return b.malformed("a call passes a value of another size than its ABI names", .{});
                }
                return place;
            },
            .nothing, .scalar => return b.copied(value, arg, alignment),
        }
    }

    /// A value in memory made for it.
    fn copied(b: *Body, value: Read, arg: *const schema.ArgAbi, alignment: u64) codegen.Error!Place {
        const layout = b.u.layoutOf(arg.layout);
        const place: Place = .{ .addr = try b.slot(layout.size, @max(alignment, layout.@"align")), .ty = arg.ty, .layout = layout };
        try b.write(place, value);
        return place;
    }

    /// `catch_unwind(try_fn, data, catch_fn)`: calls `try_fn(data)` and returns 0, or, when it unwinds, calls
    /// `catch_fn(data, exception)` and returns 1 (`intrinsics.rustTry`, here in the calling function). What the landing
    /// pad needs is in slots, and the destination is reached only after the paths join: no register is live into it.
    fn catchUnwind(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!void {
        if (call.args.len != 3) return b.malformed("`catch_unwind` is passed {d} values", .{call.args.len});
        const try_fn = try b.scalarOf(&call.args[0], .pointer);
        const data = try b.scalarOf(&call.args[1], .pointer);
        const catch_fn = try b.scalarOf(&call.args[2], .pointer);
        const result = try b.slot(word, word);
        const done = b.label();
        const zero = try b.constant(0);
        try b.storeScalar(.{ .v = zero, .kind = usize_kind }, result, usize_kind);
        var pad: ?u32 = null;
        // Nothing unwinds in a program that aborts, so there is nothing to catch.
        if (b.u.source.panic_strategy == .unwind) {
            const personality = b.u.source.eh_personality;
            if (personality == null) return b.unsupported("unwinding on a target without landing pads", .{});
            const data_slot = try b.slot(word, word);
            const catch_slot = try b.slot(word, word);
            try b.storeScalar(data, data_slot, usize_kind);
            try b.storeScalar(catch_fn, catch_slot, usize_kind);
            const label_of: u32 = @intCast(b.pads.items.len);
            try b.pads.append(b.u.arena, .{ .label = label_of, .action = .{ .caught = .{ .data = data_slot, .catch_fn = catch_slot, .result = result, .done = done } } });
            pad = label_of;
        }
        _ = try b.emitCall(.{ .address = try_fn.v }, &.{data.v}, .{ .pad = pad });
        try b.goTo(done);
        try b.bind(done);
        const destination = try b.placeOf(&call.destination);
        const kind = try b.scalarAt(destination, "the result of `catch_unwind`");
        try b.write(destination, .{ .scalar = try b.loadScalar(result, kind) });
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    fn typeArg(b: *const Body, intrinsic: *const @FieldType(schema.Callee, "intrinsic"), name: []const u8) codegen.Error!schema.TypeId {
        if (intrinsic.generic_args.len == 0 or intrinsic.generic_args[0] != .type) return b.malformed("`{s}` without the type it is about", .{name});
        return intrinsic.generic_args[0].type.ty;
    }

    /// The size and the alignment of a value of `ty`, from what its pointer carries where the type has no size of its
    /// own (`intrinsics.sizeAndAlign`).
    fn sizeAndAlign(b: *Body, ty: schema.TypeId, carried: ?VReg) codegen.Error![2]VReg {
        const layout = try b.laidOut(ty, "the size of a value");
        const name = b.u.typeLabel(ty);
        if (!function.unsized(layout)) {
            if (carried != null) return b.malformed("a wide pointer to `{f}`, which has a size", .{name});
            return .{ try b.constant(@intCast(layout.size)), try b.constant(@intCast(layout.@"align")) };
        }
        switch (b.u.typeOf(ty).kind) {
            .slice, .str => {
                const len = carried orelse return b.malformed("a thin pointer to `{f}`", .{name});
                const stride = switch (layout.fields) {
                    .array => |array| array.stride,
                    else => return b.malformed("`{f}` is not laid out as an array", .{name}),
                };
                return .{ try b.arithImm(.mul, len, @intCast(stride)), try b.constant(@intCast(layout.@"align")) };
            },
            // The vtable of the type behind a trait object says both, after its drop glue.
            .dynamic => {
                const vtable = carried orelse return b.malformed("a thin pointer to `{f}`", .{name});
                const size = b.vreg();
                const alignment = b.vreg();
                try b.load(size, .word, vtable, word);
                try b.load(alignment, .word, vtable, 2 * word);
                return .{ size, alignment };
            },
            // A struct or a tuple that ends with such a value, as rustc computes it (`size_and_align_of_dst`): the
            // last field starts after the others, the value is aligned to the larger of the two alignments, and its
            // size is rounded up to that.
            .adt, .tuple => {
                const last, const pack = switch (b.u.typeOf(ty).kind) {
                    .adt => |adt| struct_tail: {
                        if (adt.kind != .@"struct" or adt.variants.len != 1 or adt.variants[0].fields.len == 0) {
                            return b.malformed("`{f}` is unsized and no struct with a last field", .{name});
                        }
                        break :struct_tail .{ adt.variants[0].fields[adt.variants[0].fields.len - 1].ty, adt.pack };
                    },
                    .tuple => |tuple| tuple_tail: {
                        if (tuple.fields.len == 0) return b.malformed("`{f}` is unsized and has no fields", .{name});
                        break :tuple_tail .{ tuple.fields[tuple.fields.len - 1], null };
                    },
                    else => unreachable,
                };
                const offsets = switch (layout.fields) {
                    .arbitrary => |fields| fields.offsets,
                    else => return b.malformed("`{f}` is not laid out as a struct", .{name}),
                };
                if (offsets.len == 0) return b.malformed("`{f}` is laid out without fields", .{name});
                const tail_size, var tail_align = try b.sizeAndAlign(last, carried);
                if (pack) |packed_to| tail_align = try b.pick(.ult, tail_align, try b.constant(@intCast(packed_to)));
                const full_align = try b.pick(.ugt, try b.constant(@intCast(layout.@"align")), tail_align);
                const unrounded = try b.arithImm(.add, tail_size, @intCast(offsets[offsets.len - 1]));
                // Rounded up to a multiple of the alignment, a power of two.
                const raised = try b.arith(.add, unrounded, try b.arithImm(.sub, full_align, 1));
                const mask = try b.arith(.sub, try b.constant(0), full_align);
                return .{ try b.arith(.@"and", raised, mask), full_align };
            },
            // An `extern type`, whose size is for foreign code to know. rustc has the program panic.
            else => return b.unsupported("the size of a value of `{f}`", .{name}),
        }
    }

    /// `x` where `x <cond> y` holds, otherwise `y`: with `ult` the smaller and with `ugt` the larger of the two.
    fn pick(b: *Body, cond: ir.CondCode, x: VReg, y: VReg) codegen.Error!VReg {
        const result = b.vreg();
        const first = b.label();
        const second = b.label();
        const join = b.label();
        try b.goIf(cond, x, y, first, second);
        try b.bind(first);
        try b.emit(.{ .copy = .{ .dst = result, .src = x } });
        try b.goTo(join);
        try b.bind(second);
        try b.emit(.{ .copy = .{ .dst = result, .src = y } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    /// Reverse the byte order within an integer register. The masks swap pairs of bytes, then pairs of
    /// 16-bit words, then the 32-bit halves. For a narrow value, the groups above its width never enter its
    /// low bits, even when the input was sign-extended. The store keeps exactly its width.
    fn byteSwap(b: *Body, input: VReg, bits: u32) codegen.Error!VReg {
        switch (bits) {
            8, 16, 32, 64 => {},
            else => return b.unsupported("a byte swap of a {d}-bit integer", .{bits}),
        }
        const stages = [_]struct { shift: u32, mask: i64 }{
            .{ .shift = 8, .mask = 0x00ff00ff00ff00ff },
            .{ .shift = 16, .mask = 0x0000ffff0000ffff },
            .{ .shift = 32, .mask = 0x00000000ffffffff },
        };
        var x = input;
        for (stages) |stage| {
            if (bits <= stage.shift) break;
            const mask = try b.constant(stage.mask);
            const shift = try b.constant(stage.shift);
            const lo = try b.arith(.@"and", x, mask);
            const hi = try b.arith(.@"and", try b.arith(.shr, x, shift), mask);
            x = try b.arith(.@"or", try b.arith(.shl, lo, shift), hi);
        }
        return x;
    }

    /// The number of bits set in a 64-bit register: sums of bits in ever wider fields, then of the bytes by a product.
    fn popCount(b: *Body, x: VReg) codegen.Error!VReg {
        const pairs = try b.arith(.sub, x, try b.arithImm(.@"and", try b.arithImm(.shr, x, 1), pop_mask_1));
        const quads = try b.arith(.add, try b.arithImm(.@"and", pairs, pop_mask_2), try b.arithImm(.@"and", try b.arithImm(.shr, pairs, 2), pop_mask_2));
        const bytes = try b.arithImm(.@"and", try b.arith(.add, quads, try b.arithImm(.shr, quads, 4)), pop_mask_4);
        return b.arithImm(.shr, try b.arithImm(.mul, bytes, pop_bytes_sum), pop_sum_shift);
    }

    /// The low `bits` of a register (8 to 64, a power of two) in reverse order, from a register with nothing set above
    /// them. Swapping neighbouring fields of 1, 2, 4, ... bits up to half the width reverses every aligned field of
    /// `bits` bits, and the one that holds the value is the low one, so no shift is left to do.
    fn bitReverse(b: *Body, x: VReg, bits: u32) codegen.Error!VReg {
        var result = x;
        var width: u32 = 1;
        while (width < bits) : (width *= 2) {
            const mask = reverse_masks[std.math.log2_int(u32, width)];
            const down = try b.arithImm(.@"and", try b.arithImm(.shr, result, width), mask);
            const up = try b.arithImm(.shl, try b.arithImm(.@"and", result, mask), width);
            result = try b.arith(.@"or", down, up);
        }
        return result;
    }

    /// The trailing zeros of a register: the ones of `!x & (x - 1)`; of 0 that is all 64.
    fn trailingZeros(b: *Body, x: VReg) codegen.Error!VReg {
        return b.popCount(try b.arith(.@"and", try b.arithImm(.xor, x, -1), try b.arithImm(.sub, x, 1)));
    }

    /// The leading zeros of a register: the bits from the highest one set down, smeared and counted, taken from 64.
    fn leadingZeros(b: *Body, x: VReg) codegen.Error!VReg {
        var smeared = x;
        var shift: i64 = 1;
        while (shift < 64) : (shift *= 2) smeared = try b.arith(.@"or", smeared, try b.arithImm(.shr, smeared, shift));
        return b.arith(.sub, try b.constant(64), try b.popCount(smeared));
    }

    /// All ones when a register is 0, else 0: a mask that keeps a value only then.
    fn allOnesIfZero(b: *Body, x: VReg) codegen.Error!VReg {
        return b.arith(.sub, try b.constant(0), try b.compare(.eq, x, try b.constant(0)));
    }

    /// The smaller of a count and `limit`.
    fn atMost(b: *Body, v: VReg, limit: u32) codegen.Error!VReg {
        const result = b.vreg();
        const big = b.label();
        const small = b.label();
        const join = b.label();
        const max = try b.constant(limit);
        try b.goIf(.ugt, v, max, big, small);
        try b.bind(big);
        try b.emit(.{ .copy = .{ .dst = result, .src = max } });
        try b.goTo(join);
        try b.bind(small);
        try b.emit(.{ .copy = .{ .dst = result, .src = v } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    /// The constant an intrinsic is instantiated with for one of its generic parameters: a `bool`, or an enum without
    /// fields (`intrinsics.Site.constArg`).
    fn constArg(b: *const Body, intrinsic: *const @FieldType(schema.Callee, "intrinsic"), index: usize) codegen.Error!u128 {
        if (index < intrinsic.generic_args.len) switch (intrinsic.generic_args[index]) {
            .@"const" => |*written| if (function.bitsOf(b.u.source, written)) |bits| return bits,
            else => {},
        };
        return b.malformed("generic argument {d} of `{s}` is not a constant written out", .{ index, intrinsic.name });
    }

    fn orderingArg(b: *const Body, intrinsic: *const @FieldType(schema.Callee, "intrinsic"), index: usize) codegen.Error!atomics.Ordering {
        const value = try b.constArg(intrinsic, index);
        return std.enums.fromInt(atomics.Ordering, value) orelse b.malformed("`{s}` with the atomic ordering {d}", .{ intrinsic.name, value });
    }

    /// `compiler_fence(SeqCst)`: the call of the single-thread fence helper.
    fn compilerFence(b: *Body) codegen.Error!void {
        const helper: atomics.Helper = .{ .op = .singlethreadfence, .ordering = .seq_cst };
        var buffer: [atomics.name_max]u8 = undefined;
        atomics.registry.add(helper);
        try atomics.registry.noteTarget(b.u.source);
        _ = try b.callC(helper.name(&buffer), &.{}, .i64);
    }

    /// An atomic intrinsic: a call of the helper that does the access (`atomics.zig`), which `zrust-codegen` writes
    /// for the crate using the native supported set or the LLVM helper provider.
    fn lowerAtomic(
        b: *Body,
        call: *const @FieldType(schema.TerminatorKind, "call"),
        intrinsic: *const @FieldType(schema.Callee, "intrinsic"),
        op: atomics.Op,
    ) codegen.Error!void {
        const name = intrinsic.name;
        if (!atomics.enabled) return b.unsupported("the intrinsic `{s}`", .{name});
        const args = call.args;
        if (args.len != op.operands()) return b.malformed("`{s}` is passed {d} values", .{ name, args.len });
        var helper: atomics.Helper = .{ .op = op, .ordering = try b.orderingArg(intrinsic, op.orderingArg()) };
        var operands: [3]VReg = undefined;
        var kind: ?schema.Scalar = null;
        if (op.operands() != 0) {
            const ty = try typeArg(b, intrinsic, name);
            const layout = try b.sized(ty, "an atomic access");
            kind = switch (layout.repr) {
                .scalar => |repr| switch (repr.scalar.primitive) {
                    .int, .pointer => repr.scalar,
                    else => null,
                },
                else => null,
            } orelse return b.malformed("`{s}` of `{f}`, which is neither an integer nor a pointer", .{ name, b.u.typeLabel(ty) });
            const bits: u16 = @intCast(layout.size * bits_per_byte);
            if (std.mem.findScalar(u16, &atomics.widths, bits) == null) return b.unsupported("the intrinsic `{s}` of {d} bits", .{ name, bits });
            helper.bits = bits;
            operands[0] = (try b.scalarOf(&args[0], .pointer)).v;
            for (args[1..], operands[1..args.len]) |*arg, *v| v.* = (try b.scalarOf(arg, null)).v;
        }
        switch (op) {
            .load, .store => if (intrinsic.generic_args.len > volatile_arg) {
                helper.@"volatile" = try b.constArg(intrinsic, volatile_arg) != 0;
            },
            .cxchg, .cxchgweak => helper.failure = try b.orderingArg(intrinsic, op.orderingArg() + 1),
            else => {},
        }
        var buffer: [atomics.name_max]u8 = undefined;
        const symbol = helper.name(&buffer);
        atomics.registry.add(helper);
        try atomics.registry.noteTarget(b.u.source);
        const result = try b.callC(symbol, operands[0..args.len], .i64);
        const destination = try b.placeOf(&call.destination);
        switch (op) {
            .store, .fence, .singlethreadfence => {},
            .cxchg, .cxchgweak => {
                // What was there, and whether it was what was expected: the tuple `(T, bool)`, compared in the bits of
                // the type (the helper gives them zero-extended, the expected value is extended as its type is).
                const pair = switch (destination.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return b.malformed("`{s}` gives something that is not a pair of scalars", .{name}),
                };
                const mask: i64 = if (helper.bits == 64) -1 else @bitCast((@as(u64, 1) << @intCast(helper.bits)) - 1);
                const expected = try b.arithImm(.@"and", operands[1], mask);
                const same = try b.compare(.eq, result, expected);
                try b.storePair(destination.addr, pair, .{ .v = result, .kind = kind.? }, .{ .v = same, .kind = pair.b });
            },
            else => try b.write(destination, .{ .scalar = .{ .v = result, .kind = try b.scalarAt(destination, "the result of an atomic access") } }),
        }
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    /// Only the measured AArch64 full-system instruction synchronization barrier is selected.
    /// Do not replace ISB with DMB, a compiler fence or a no-op. The local leaf executes real ISB;
    /// the opaque call remains a side-effecting IR operation and prevents memory-motion across it.
    fn lowerLlvmIntrinsic(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        if (b.u.module.target.arch == .aarch64) {
            if (std.mem.eql(u8, name, "llvm.aarch64.neon.umaxp.v16i8")) return b.neonPairwiseMax(call, name);
            if (std.mem.eql(u8, name, "llvm.aarch64.neon.tbl1.v16i8")) return b.neonTable(call, name);
            const sqdmulh = "llvm.aarch64.neon.sqdmulh.";
            if (std.mem.startsWith(u8, name, sqdmulh)) for ([_][]const u8{ "v4i16", "v8i16", "v2i32", "v4i32" }) |shape| {
                if (std.mem.eql(u8, name[sqdmulh.len..], shape)) return b.neonDoublingMulHigh(call, name);
            };
        }
        if (!std.mem.eql(u8, name, "llvm.aarch64.isb") or b.u.module.target.arch != .aarch64) {
            return b.unsupported("the LLVM intrinsic `{s}`", .{name});
        }
        if (call.args.len != 1) return b.malformed("`llvm.aarch64.isb` requires one immediate", .{});
        const operand = &call.args[0];
        if (operand.* != .constant) return b.unsupported("a nonconstant LLVM AArch64 ISB immediate", .{});
        const c = &operand.constant;
        const layout = try b.sized(c.ty, "an ISB immediate");
        if (layout.size != 4 or layout.repr != .scalar or layout.repr.scalar.scalar.primitive != .int or c.value != .memory) {
            return b.malformed("`llvm.aarch64.isb` requires an i32 constant", .{});
        }
        if (!native_barrier.supportsImmediate(layout.repr.scalar.scalar.primitive.int.bits, c.value.memory.bytes, c.value.memory.relocs.len)) {
            return b.unsupported("an LLVM AArch64 ISB immediate other than SY (15)", .{});
        }
        const destination = try b.placeOf(&call.destination);
        if (destination.layout.size != 0) return b.malformed("`llvm.aarch64.isb` returns a value", .{});
        const target = call.target orelse return b.malformed("`llvm.aarch64.isb` has no return edge", .{});
        _ = try b.callNamed(try b.u.isbSy(), &.{}, .i64);
        try b.jump(target);
    }

    /// The function a call is made to, if its body is lowered in place of the call: what LLVM's `AlwaysInliner` does at
    /// every optimization level for a callee marked `#[inline(always)]`, which rustc then gives a copy of in the unit
    /// of each caller. Not a callee that is not to be optimized, that has target features of its own, that is passed
    /// its caller's location, that has cleanup blocks or catches what unwinds (a landing pad of its own), or that is
    /// already being lowered in place further out (recursion); not past `inline_depth_max` calls deep or a body of more
    /// than `inline_statements_max` statements, which bound how much one call can grow its caller.
    fn inlinable(b: *const Body, call: *const @FieldType(schema.TerminatorKind, "call")) ?*const schema.Function {
        const u = b.u;
        const symbol = switch (call.callee) {
            .direct => |direct| direct.symbol,
            else => return null,
        };
        const item = u.bodies[symbol.index()] orelse return null;
        const attrs = switch (u.source.symbols[symbol.index()].kind) {
            .@"fn" => |kind| &u.source.fn_attrs[kind.attrs.index()],
            .static => return null,
        };
        if (attrs.@"inline" != .always and attrs.@"inline" != .force) return null;
        if (attrs.optimize == .none or attrs.target_features.len != 0) return null;
        if (item.track_caller or call.caller_location != null or call.target == null) return null;
        const callee = &item.body;
        if (callee.arg_count != call.args.len or callee.locals.len <= callee.arg_count) return null;
        var depth: u32 = 0;
        var outer = b.frame;
        while (outer) |frame| : (outer = frame.outer) {
            if (frame.symbol == symbol) return null;
            depth += 1;
        }
        if (depth >= inline_depth_max) return null;
        var statements: usize = 0;
        for (callee.blocks) |*block| {
            if (block.cleanup) return null;
            statements += block.statements.len + 1;
            switch (block.terminator.kind) {
                .@"resume" => return null,
                .call => |*inner| if (inner.callee == .intrinsic and std.mem.eql(u8, inner.callee.intrinsic.name, "catch_unwind")) return null,
                else => {},
            }
        }
        if (statements > inline_statements_max) return null;
        return item;
    }

    /// Lowers the body of `item` in place of a call of it (`inlinable`). Its arguments are written to locals of its
    /// own, as a call would pass them; its blocks get labels of their own; its `return` writes the result to the
    /// call's destination and goes on to the call's target. Its instructions are at the position of the call: zjit's
    /// line tables have no frames for inlined calls (`locate`).
    fn lowerInlined(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), item: *const schema.Function) codegen.Error!void {
        const u = b.u;
        const callee = &item.body;
        // What the call names, read in the caller's body.
        const destination = try b.placeOf(&call.destination);
        const values = try u.arena.alloc(Read, call.args.len);
        for (call.args, values) |*operand, *value| value.* = try b.read(operand);
        const fn_abi = function.calledThrough(u.source, call) orelse return b.malformed("a call without an ABI", .{});
        const frame: Frame = .{
            .first_label = b.labels,
            .after = b.blockRef(call.target.?),
            .destination = destination,
            .unwind = b.unwindingOut(fn_abi, call.unwind),
            .site = b.lines.pending orelse b.lines.last,
            .symbol = call.callee.direct.symbol,
            .depth = if (b.frame) |outer| outer.depth + 1 else 1,
            .outer = b.frame,
        };
        b.labels += b.fit(u32, callee.blocks.len);

        const saved = .{ b.mir, b.locals, b.mentions, b.second_reads, b.frame, b.at, b.fused, b.fusing };
        defer b.mir, b.locals, b.mentions, b.second_reads, b.frame, b.at, b.fused, b.fusing = saved;
        b.mir = callee;
        b.frame = &frame;
        const in_registers = try b.registerLocals();
        const locals = try u.arena.alloc(Place, callee.locals.len);
        for (callee.locals, locals, in_registers, 0..) |declared, *place, keep, index| {
            place.* = if (keep) try b.held(declared.ty) else try b.local(declared.ty);
            if (index >= 1 and index <= callee.arg_count) try b.write(place.*, values[index - 1]);
        }
        b.locals = locals;
        try b.goTo(b.blockRefAt(0));

        const live = try b.reachable();
        for (callee.blocks, live, 0..) |*block, is_live, index| {
            try b.startBlock(b.blockRefAt(index));
            if (!is_live) {
                try b.goTo(b.blockRefAt(index));
                continue;
            }
            // Each block of the callee says where the call is: the block written before it need not run before it.
            b.lines.block();
            if (frame.site) |site| b.lines.statement(site);
            b.fused = null;
            const fuse = b.fusible(block);
            for (block.statements, 0..) |*statement, statement_index| {
                b.at = .{ .block = index, .statement = statement_index };
                b.fusing = fuse and statement_index + 1 == block.statements.len;
                try b.lowerStatement(statement);
                b.fusing = false;
            }
            b.at = .{ .block = index, .statement = block.statements.len };
            try b.lowerTerminator(&block.terminator);
        }
    }

    /// An intrinsic that has a body of its own, built in a few instructions rather than called: what LLVM does at
    /// every optimization level, where zjit would call a function that calls another for one shift or comparison.
    /// False, with nothing emitted, for one zjit leaves to its body: another intrinsic, or a type it does not take
    /// (a 128-bit integer, `f16`, a swap of many bytes).
    fn lowerWithoutFallback(
        b: *Body,
        call: *const @FieldType(schema.TerminatorKind, "call"),
        intrinsic: *const @FieldType(schema.Callee, "intrinsic"),
    ) codegen.Error!bool {
        const Built = enum { cold_path, is_val_statically_known, integer_min, integer_max, disjoint_bitor, rotate_left, rotate_right, unchecked_funnel_shl, unchecked_funnel_shr, select_unpredictable, typed_swap_nonoverlapping, sqrt };
        const name = intrinsic.name;
        const built = std.meta.stringToEnum(Built, name) orelse return false;
        const args = call.args;
        const expected: usize = switch (built) {
            .cold_path => 0,
            .is_val_statically_known, .sqrt => 1,
            .integer_min, .integer_max, .disjoint_bitor, .rotate_left, .rotate_right, .typed_swap_nonoverlapping => 2,
            .unchecked_funnel_shl, .unchecked_funnel_shr, .select_unpredictable => 3,
        };
        if (args.len != expected) return b.malformed("`{s}` is passed {d} values", .{ name, args.len });
        // The type the intrinsic is about, where the choice depends on it.
        const kind: ?schema.Scalar = switch (built) {
            .cold_path, .is_val_statically_known, .select_unpredictable, .typed_swap_nonoverlapping => null,
            else => b.heldKind(try typeArg(b, intrinsic, name)) orelse return false,
        };
        switch (built) {
            .integer_min, .integer_max, .rotate_left, .rotate_right, .unchecked_funnel_shl, .unchecked_funnel_shr => {
                if (kind.?.primitive != .int) return false;
            },
            .disjoint_bitor => if (kind.?.primitive != .int and kind.?.primitive != .bool) return false,
            .sqrt => if (kind.?.primitive != .float) return false,
            .typed_swap_nonoverlapping => if ((try b.sized(try typeArg(b, intrinsic, name), "a swap")).size > inline_copy_max) return false,
            else => {},
        }
        const destination = try b.placeOf(&call.destination);
        switch (built) {
            // A hint for the layout of the code, which zjit does not move.
            .cold_path => {},
            // zjit knows no value while it compiles.
            .is_val_statically_known => {
                const answer: Value = .{ .v = try b.constant(0), .kind = try b.scalarAt(destination, "an answer") };
                try b.write(destination, .{ .scalar = answer });
            },
            .integer_min, .integer_max => {
                const x = try b.scalarOf(&args[0], .int);
                const y = try b.scalarOf(&args[1], .int);
                // Both are extended as their type is, so a comparison of the registers is one of the values.
                const less: ir.CondCode = if ((try b.intInfo(kind.?)).signed) .lt else .ult;
                const smaller = if (built == .integer_min) x.v else y.v;
                const larger = if (built == .integer_min) y.v else x.v;
                try b.write(destination, .{ .scalar = .{ .v = try b.choose(less, x.v, y.v, smaller, larger), .kind = kind.? } });
            },
            // The bits of the two are disjoint, so `or` is what adding them would give; it keeps the extension too.
            .disjoint_bitor => {
                const x = try b.scalarOf(&args[0], null);
                const y = try b.scalarOf(&args[1], null);
                try b.write(destination, .{ .scalar = .{ .v = try b.arith(.@"or", x.v, y.v), .kind = kind.? } });
            },
            .rotate_left, .rotate_right, .unchecked_funnel_shl, .unchecked_funnel_shr => {
                const info = try b.intInfo(kind.?);
                const rotate = built == .rotate_left or built == .rotate_right;
                const high = try b.scalarOf(&args[0], .int);
                const low = if (rotate) high else try b.scalarOf(&args[1], .int);
                const amount = try b.scalarOf(&args[if (rotate) 1 else 2], .int);
                // A rotation by any amount is one by the amount modulo the width; a funnel shift is promised one less
                // than the width.
                const shift = if (rotate) try b.arithImm(.@"and", amount.v, info.bits - 1) else amount.v;
                const left = built == .rotate_left or built == .unchecked_funnel_shl;
                const shifted = try b.funnel(left, high.v, low.v, shift, info.bits);
                try b.write(destination, .{ .scalar = .{ .v = shifted, .kind = kind.? } });
            },
            // Both values are read before the branch, and whichever is not chosen is forgotten, as the body does.
            .select_unpredictable => {
                const chosen = try b.scalarOf(&args[0], .bool);
                const yes = try b.read(&args[1]);
                const no = try b.read(&args[2]);
                const then = b.label();
                const otherwise = b.label();
                const join = b.label();
                try b.goIf(.ne, chosen.v, try b.constant(0), then, otherwise);
                try b.bind(then);
                try b.write(destination, yes);
                try b.goTo(join);
                try b.bind(otherwise);
                try b.write(destination, no);
                try b.goTo(join);
                try b.bind(join);
            },
            // Two values that do not overlap, swapped a register's worth at a time.
            .typed_swap_nonoverlapping => {
                const size = (try b.sized(try typeArg(b, intrinsic, name), "a swap")).size;
                const x = try b.scalarOf(&args[0], .pointer);
                const y = try b.scalarOf(&args[1], .pointer);
                var done: u64 = 0;
                for ([_]u64{ 8, 4, 2, 1 }) |bytes| {
                    const how = Access.int(bytes, false).?;
                    while (size - done >= bytes) : (done += bytes) {
                        const from_x = b.vreg();
                        const from_y = b.vreg();
                        try b.load(from_x, how, x.v, done);
                        try b.load(from_y, how, y.v, done);
                        try b.store(how, x.v, done, from_y);
                        try b.store(how, y.v, done, from_x);
                    }
                }
            },
            // The C library's, which the body calls through `libm` too.
            .sqrt => {
                const x = try b.scalarOf(&args[0], .float);
                const t = try b.tyOf(kind.?);
                const root = try b.callC(if (t == .f32) "sqrtf" else "sqrt", &.{x.v}, t);
                try b.write(destination, .{ .scalar = .{ .v = root, .kind = kind.? } });
            },
        }
        const target = call.target orelse {
            try b.deadEnd();
            return true;
        };
        try b.jump(target);
        return true;
    }

    /// `x` where `a cond b` holds, `y` otherwise.
    fn choose(b: *Body, cond: ir.CondCode, a: VReg, c: VReg, x: VReg, y: VReg) codegen.Error!VReg {
        const result = b.vreg();
        const yes = b.label();
        const no = b.label();
        const join = b.label();
        try b.goIf(cond, a, c, yes, no);
        try b.bind(yes);
        try b.emit(.{ .copy = .{ .dst = result, .src = x } });
        try b.goTo(join);
        try b.bind(no);
        try b.emit(.{ .copy = .{ .dst = result, .src = y } });
        try b.goTo(join);
        try b.bind(join);
        return result;
    }

    /// The low `bits` of `high:low`, the two side by side, shifted left (the high half of the result) or right (the
    /// low half) by `shift`, which is less than `bits`. The bits above the type are left as they come: a store to
    /// the destination narrows and extends them.
    fn funnel(b: *Body, left: bool, high: VReg, low: VReg, shift: VReg, bits: u32) codegen.Error!VReg {
        // The bits of the type alone: a signed value was loaded extended.
        const mask: i64 = if (bits >= 64) -1 else @bitCast((@as(u64, 1) << @intCast(bits)) - 1);
        // `bits - shift` is the width when the shift is 0, a shift no instruction makes the same way on every
        // target: one bit, then the rest.
        const rest = try b.arith(.sub, try b.constant(bits - 1), shift);
        if (left) {
            const bottom = try b.arithImm(.shr, try b.arithImm(.@"and", low, mask), 1);
            return b.arith(.@"or", try b.arith(.shl, high, shift), try b.arith(.shr, bottom, rest));
        }
        const top = try b.arithImm(.shl, high, 1);
        return b.arith(.@"or", try b.arith(.shr, try b.arithImm(.@"and", low, mask), shift), try b.arith(.shl, top, rest));
    }

    /// The few intrinsics without a body that zjit builds itself; the rest are refused.
    fn lowerIntrinsic(
        b: *Body,
        call: *const @FieldType(schema.TerminatorKind, "call"),
        intrinsic: *const @FieldType(schema.Callee, "intrinsic"),
    ) codegen.Error!void {
        const name = intrinsic.name;
        if (std.mem.startsWith(u8, name, atomic_prefix)) {
            if (std.meta.stringToEnum(atomics.Op, name[atomic_prefix.len..])) |op| return b.lowerAtomic(call, intrinsic, op);
        }
        const Known = enum { abort_immediate, assert_inhabited, bitreverse, black_box, bswap, caller_location, catch_unwind, copy, ctlz, ctlz_nonzero, ctpop, cttz, cttz_nonzero, compare_bytes, raw_eq, arith_offset, exact_div, saturating_add, saturating_sub, ptr_mask, ptr_offset_from, ptr_offset_from_unsigned, simd_splat, simd_and, simd_or, simd_xor, simd_eq, simd_reduce_all, size_of_val, align_of_val, write_bytes, volatile_load, unaligned_volatile_load, volatile_store, unaligned_volatile_store };
        const known = std.meta.stringToEnum(Known, name) orelse return b.simdByLanes(call, name);
        const args = call.args;
        if (known == .catch_unwind) return b.catchUnwind(call);
        const expected: usize = switch (known) {
            .abort_immediate, .caller_location => 0,
            .catch_unwind => unreachable,
            .bitreverse, .black_box, .bswap, .ctlz, .ctlz_nonzero, .ctpop, .cttz, .cttz_nonzero, .simd_splat, .simd_reduce_all, .size_of_val, .align_of_val, .volatile_load, .unaligned_volatile_load => 1,
            .ptr_mask, .ptr_offset_from, .ptr_offset_from_unsigned, .raw_eq, .arith_offset, .exact_div, .saturating_add, .saturating_sub, .simd_and, .simd_or, .simd_xor, .simd_eq, .volatile_store, .unaligned_volatile_store => 2,
            .copy, .write_bytes, .compare_bytes => 3,
            .assert_inhabited => 0,
        };
        if (args.len != expected) return b.malformed("`{s}` is passed {d} values", .{ name, args.len });
        const destination = try b.placeOf(&call.destination);
        switch (known) {
            .abort_immediate => return b.trap(),
            .catch_unwind => unreachable,
            .assert_inhabited => {
                const ty = try typeArg(b, intrinsic, name);
                // rustc has the call panic with the name of the type, through a function no MIR names.
                if ((try b.laidOut(ty, "a value")).uninhabited) {
                    return b.unsupported("`assert_inhabited` of `{f}`, a type without values", .{b.u.typeLabel(ty)});
                }
            },
            // The order is that of `memcmp`, whose C `int` the store to the destination keeps.
            .compare_bytes => {
                const left = try b.scalarOf(&args[0], .pointer);
                const right = try b.scalarOf(&args[1], .pointer);
                const count = try b.scalarOf(&args[2], .int);
                const order = try b.callC("memcmp", &.{ left.v, right.v, count.v }, .i64);
                try b.write(destination, .{ .scalar = .{ .v = order, .kind = try b.scalarAt(destination, "an order") } });
            },
            // A pointer moved by a number of values, wrapping around the address space: no promise to stay in bounds.
            .arith_offset => {
                const element = try b.sized(try typeArg(b, intrinsic, name), "a pointer moved by values");
                const from = try b.scalarOf(&args[0], .pointer);
                const count = try b.scalarOf(&args[1], .int);
                const bytes = try b.arithImm(.mul, count.v, @intCast(element.size));
                const moved = try b.arith(.add, from.v, bytes);
                try b.write(destination, .{ .scalar = .{ .v = moved, .kind = try b.scalarAt(destination, "a pointer") } });
            },
            // ptr_mask<T>(*const T, usize) -> *const T is a thin pointer whose address bits
            // are ANDed with the mask. This does not dereference the result or assert it is in bounds;
            // the native backend carries pointer values in full-width general-purpose registers.
            .ptr_mask => {
                const ptr = try b.scalarOf(&args[0], .pointer);
                const mask = try b.scalarOf(&args[1], .int);
                const kind = try b.scalarAt(destination, "a masked pointer");
                if (kind.primitive != .pointer or mask.kind.primitive.int.bits != word * 8 or mask.kind.primitive.int.signed) {
                    return b.malformed("`ptr_mask` requires a thin pointer and an unsigned pointer-width mask", .{});
                }
                if (ptr.kind.primitive.pointer.address_space != 0 or kind.primitive.pointer.address_space != 0) {
                    return b.unsupported("a pointer mask in a non-default address space", .{});
                }
                try b.write(destination, .{ .scalar = .{ .v = try b.arith(.@"and", ptr.v, mask.v), .kind = kind } });
            },
            .exact_div => {
                // A 128-bit integer is two halves in memory: refused, as for `saturating_*`.
                const first = try b.read(&args[0]);
                if (first == .memory) return b.unsupported("the intrinsic `{s}` of a 128-bit integer", .{name});
                const left = try b.scalarIn(first, .int);
                const right = try b.scalarOf(&args[1], .int);
                const info = try b.intInfo(left.kind);
                // The caller promises an exact quotient and a divisor that is neither zero nor an overflowing -1, so
                // the plain division of the `Div` operator gives it.
                const quotient = if (info.bits == 64 and !info.signed) (try b.udiv(left.v, right.v))[0] else try b.arith(.sdiv, left.v, right.v);
                try b.write(destination, .{ .scalar = .{ .v = quotient, .kind = left.kind } });
            },
            .saturating_add, .saturating_sub => {
                const first = try b.read(&args[0]);
                const op: schema.BinOp = if (known == .saturating_add) .add else .sub;
                if (try b.wideIn(first)) |x| {
                    const y = try b.wideFrom(try b.read(&args[1]), x.signed);
                    try b.wideSaturating(op, x, y, destination.addr);
                    return b.afterCall(call);
                }
                const left = try b.scalarIn(first, .int);
                const right = try b.scalarOf(&args[1], .int);
                const saturated = try b.saturating(op, left, right);
                try b.write(destination, .{ .scalar = saturated });
            },
            // Whether the bytes of two values of a type without padding are the same: `memcmp` of its size is 0.
            .raw_eq => {
                const ty = try b.sized(try typeArg(b, intrinsic, name), "a comparison of bytes");
                const left = try b.scalarOf(&args[0], .pointer);
                const right = try b.scalarOf(&args[1], .pointer);
                const order = try b.callC("memcmp", &.{ left.v, right.v, try b.constant(@intCast(ty.size)) }, .i64);
                // `memcmp` returns a C `int`: the bits above it are not part of the result.
                const low = try b.arithImm(.@"and", order, c_int_mask);
                const same = try b.compare(.eq, low, try b.constant(0));
                try b.write(destination, .{ .scalar = .{ .v = same, .kind = try b.scalarAt(destination, "a comparison") } });
            },
            .size_of_val, .align_of_val => {
                const ty = try typeArg(b, intrinsic, name);
                const carried: ?VReg = switch (try b.read(&args[0])) {
                    .scalar => null,
                    .memory => |wide| switch (wide.layout.repr) {
                        .scalar_pair => |pair| (try b.loadPair(wide.addr, pair))[1].v,
                        else => return b.malformed("`{s}` of a value that is no pointer", .{name}),
                    },
                    .nothing => return b.malformed("`{s}` of a value without a size", .{name}),
                };
                const size, const alignment = try b.sizeAndAlign(ty, carried);
                const kind = try b.scalarAt(destination, "a size");
                try b.write(destination, .{ .scalar = .{ .v = if (known == .size_of_val) size else alignment, .kind = kind } });
            },
            // The caller promises that the bytes between the two are a whole number of values, and for the unsigned
            // one that the first pointer is not before the second.
            .ptr_offset_from, .ptr_offset_from_unsigned => {
                const element = try b.sized(try typeArg(b, intrinsic, name), "the distance between two values");
                const to = try b.scalarOf(&args[0], .pointer);
                const from = try b.scalarOf(&args[1], .pointer);
                const bytes = try b.arith(.sub, to.v, from.v);
                const size = try b.constant(@intCast(element.size));
                const count = if (known == .ptr_offset_from) try b.arith(.sdiv, bytes, size) else (try b.udiv(bytes, size))[0];
                try b.write(destination, .{ .scalar = .{ .v = count, .kind = try b.scalarAt(destination, "a distance") } });
            },
            .bswap => {
                const value = try b.read(&args[0]);
                const kind = try b.scalarAt(destination, "a byte swap result");
                if (kind.primitive != .int) return b.malformed("`bswap` returns a non-integer", .{});
                if (try b.wideIn(value)) |wide| {
                    if (!isWide(kind)) return b.malformed("`bswap` changes the integer width", .{});
                    // A 128-bit permutation reverses the bytes in each half and swaps the halves.
                    try b.storeHalves(destination.addr, .{
                        try b.byteSwap(wide.halves[1], 64),
                        try b.byteSwap(wide.halves[0], 64),
                    });
                } else {
                    const operand = try b.scalarIn(value, .int);
                    const info = try b.intInfo(operand.kind);
                    if (kind.primitive.int.bits != info.bits) return b.malformed("`bswap` changes the integer width", .{});
                    try b.write(destination, .{ .scalar = .{ .v = try b.byteSwap(operand.v, info.bits), .kind = kind } });
                }
            },
            .bitreverse, .ctlz, .ctlz_nonzero, .ctpop, .cttz, .cttz_nonzero => {
                const value = try b.read(&args[0]);
                const counted = if (value == .memory) wide_count: {
                    const wide = (try b.wideIn(value)) orelse return b.unsupported("the intrinsic `{s}` of a non-scalar value", .{name});
                    const lo, const hi = wide.halves;
                    break :wide_count switch (known) {
                        // Population count is additive over disjoint halves. The sign bit is just a bit.
                        .ctpop => try b.arith(.add, try b.popCount(lo), try b.popCount(hi)),
                        // The bits of each half reversed, and the halves swapped.
                        .bitreverse => {
                            try b.storeHalves(destination.addr, .{ try b.bitReverse(hi, 64), try b.bitReverse(lo, 64) });
                            return b.afterCall(call);
                        },
                        // The count of the low half, which is 64 when it is 0; then those of the high half go on it.
                        .cttz, .cttz_nonzero => try b.arith(.add, try b.trailingZeros(lo), try b.arith(.@"and", try b.trailingZeros(hi), try b.allOnesIfZero(lo))),
                        else => try b.arith(.add, try b.leadingZeros(hi), try b.arith(.@"and", try b.leadingZeros(lo), try b.allOnesIfZero(hi))),
                    };
                } else narrow_count: {
                    const operand = try b.scalarIn(value, .int);
                    const info = try b.intInfo(operand.kind);
                    // The bits of the type alone: a signed value was loaded extended.
                    const x = if (info.bits < 64) try b.arithImm(.@"and", operand.v, @bitCast((@as(u64, 1) << @intCast(info.bits)) - 1)) else operand.v;
                    break :narrow_count switch (known) {
                        .bitreverse => try b.bitReverse(x, info.bits),
                        .ctpop => try b.popCount(x),
                        // Of 0 the count is 64, cut to the width of the type.
                        .cttz, .cttz_nonzero => try b.atMost(try b.trailingZeros(x), info.bits),
                        else => try b.arith(.sub, try b.leadingZeros(x), try b.constant(64 - @as(i64, info.bits))),
                    };
                };
                try b.write(destination, .{ .scalar = .{ .v = counted, .kind = try b.scalarAt(destination, "a bit count") } });
            },
            .simd_splat => {
                // Keep the already-tested cross-target u8x16 scalarized memory path.
                // Other exact integer D/Q shapes are Apple ARM64 only.
                const vector = switch (destination.layout.repr) {
                    .vector => |repr| repr,
                    else => return b.simdByLanes(call, name),
                };
                const byte_path = destination.layout.size == 16 and destination.layout.@"align" == 16 and !destination.layout.uninhabited and
                    vector.count == 16 and vector.element.primitive == .int and vector.element.primitive.int.bits == 8 and
                    !vector.element.primitive.int.signed;
                if (byte_path) {
                    if (vector.element.valid_range) |range| {
                        if (range.start != 0 or range.end != 255) return b.simdByLanes(call, name);
                    }
                    const lane = try b.scalarOf(&args[0], .int);
                    if (!std.meta.eql(lane.kind.primitive, vector.element.primitive)) return b.malformed("`simd_splat` changes the lane type", .{});
                    const byte = try b.arithImm(.@"and", lane.v, 0xff);
                    const word_value = try b.arithImm(.mul, byte, 0x0101010101010101);
                    try b.storeHalves(destination.addr, .{ word_value, word_value });
                } else {
                    const shape = b.vectorShape(destination.layout) orelse return b.simdByLanes(call, name);
                    if (shape.element.primitive != .int) return b.simdByLanes(call, name);
                    const lane = try b.scalarOf(&args[0], .int);
                    if (!std.meta.eql(lane.kind.primitive, shape.element.primitive)) return b.malformed("`simd_splat` changes the lane type", .{});
                    const v = b.vreg();
                    b.func.vector_abi = true;
                    try b.emit(.{ .splat = .{ .ty = shape.ty.asIr(), .dst = v, .src = lane.v } });
                    try b.storeVector(destination, shape, v);
                }
            },
            .simd_and, .simd_or, .simd_xor => {
                const shape = b.vectorShape(destination.layout) orelse return b.simdByLanes(call, name);
                if (shape.element.primitive != .int) return b.simdByLanes(call, name);
                // Both source values must have the exact same full-bit primitive and lane layout.
                // Read both before writing the destination (which may also be a source).
                const a = switch (try b.read(&args[0])) {
                    .memory => |place| try b.loadVector(place, shape),
                    else => return b.simdByLanes(call, name),
                };
                const c = switch (try b.read(&args[1])) {
                    .memory => |place| try b.loadVector(place, shape),
                    else => return b.simdByLanes(call, name),
                };
                const v = b.vreg();
                b.func.vector_abi = true;
                try b.emit(.{ .typed = .{ .op = switch (known) {
                    .simd_and => .@"and",
                    .simd_or => .@"or",
                    .simd_xor => .xor,
                    else => unreachable,
                }, .ty = shape.ty.asIr(), .dst = v, .a = a, .b = c } });
                try b.storeVector(destination, shape, v);
            },
            .simd_eq => {
                // The result is a same-width integer mask, not a scalar bool. Only
                // explicitly proven opaque integer shapes use a vector compare;
                // other predicates and float lanes are built lane by lane.
                const to = b.vectorShape(destination.layout) orelse return b.simdByLanes(call, name);
                if (to.shape == null or to.element.primitive != .int or !to.element.primitive.int.signed)
                    return b.simdByLanes(call, name);
                const left = switch (try b.read(&args[0])) {
                    .memory => |place| place,
                    else => return b.simdByLanes(call, name),
                };
                const from = b.vectorShape(left.layout) orelse return b.simdByLanes(call, name);
                if (from.shape != to.shape or from.element.primitive != .int or from.count != to.count or
                    from.element.primitive.int.bits != to.element.primitive.int.bits)
                    return b.simdByLanes(call, name);
                const a = try b.loadVector(left, from);
                const c = switch (try b.read(&args[1])) {
                    .memory => |place| try b.loadVector(place, from),
                    else => return b.simdByLanes(call, name),
                };
                const v = b.vreg();
                b.func.vector_abi = true;
                try b.emit(.{ .fcmp = .{ .cond = .eq, .ty = .v2i64, .dst = v, .a = a, .b = c } });
                try b.storeVector(destination, to, v);
            },
            .simd_reduce_all => {
                // Rust reads the lane sign bits, not whether the entire lane is
                // all ones. Only the independently verified signed opaque shapes.
                const source = switch (try b.read(&args[0])) {
                    .memory => |place| place,
                    else => return b.simdByLanes(call, name),
                };
                const shape = b.vectorShape(source.layout) orelse return b.simdByLanes(call, name);
                if (shape.shape == null or shape.element.primitive != .int or !shape.element.primitive.int.signed)
                    return b.simdByLanes(call, name);
                const result = try b.scalarAt(destination, "a SIMD mask reduction result");
                if (result.primitive != .bool) return b.malformed("`simd_reduce_all` returns a non-boolean", .{});
                const input = try b.loadVector(source, shape);
                const v = b.vreg();
                b.func.vector_abi = true;
                try b.emit(.{ .extract = .{ .ty = .v2i64, .dst = v, .src = input, .lane = 0, .all_sign_bits = true } });
                try b.write(destination, .{ .scalar = .{ .v = v, .kind = result } });
            },
            // The value is all a caller may rely on; hiding where it came from is a hint for an optimizer.
            .black_box => try b.write(destination, try b.read(&args[0])),
            .caller_location => {
                const location = if (call.caller_location) |*location| location else {
                    return b.malformed("`caller_location` without the location to give", .{});
                };
                const kind = try b.scalarAt(destination, "the location of a caller");
                try b.write(destination, .{ .scalar = .{ .v = try b.locationOf(location), .kind = kind } });
            },
            // zjit's loads and stores need no alignment on either target, so the unaligned forms are the same code.
            .volatile_load, .unaligned_volatile_load => {
                const ty = try typeArg(b, intrinsic, name);
                const layout = try b.sized(ty, "a volatile read");
                if (layout.size != destination.layout.size) return b.malformed("`{s}` of {d} bytes into a place of {d}", .{ name, layout.size, destination.layout.size });
                const src = try b.scalarOf(&args[0], .pointer);
                try b.volatileRead(destination, .{ .addr = .{ .base = .{ .vreg = src.v } }, .ty = ty, .layout = layout });
            },
            .volatile_store, .unaligned_volatile_store => {
                const ty = try typeArg(b, intrinsic, name);
                const layout = try b.sized(ty, "a volatile write");
                const dst = try b.scalarOf(&args[0], .pointer);
                try b.volatileWrite(.{ .addr = .{ .base = .{ .vreg = dst.v } }, .ty = ty, .layout = layout }, try b.read(&args[1]));
            },
            .copy, .write_bytes => {
                if (intrinsic.generic_args.len == 0 or intrinsic.generic_args[0] != .type) {
                    return b.malformed("`{s}` without the type of its values", .{name});
                }
                const element = try b.sized(intrinsic.generic_args[0].type.ty, "a copy of values");
                if (known == .copy) {
                    const src = try b.scalarOf(&args[0], .pointer);
                    const dst = try b.scalarOf(&args[1], .pointer);
                    const count = try b.scalarOf(&args[2], .int);
                    const size = try b.arithImm(.mul, count.v, @intCast(element.size));
                    // The two may overlap, which is what tells `copy` from `copy_nonoverlapping`.
                    _ = try b.callC("memmove", &.{ dst.v, src.v, size }, .i64);
                } else {
                    const dst = try b.scalarOf(&args[0], .pointer);
                    const byte = try b.scalarOf(&args[1], .int);
                    const count = try b.scalarOf(&args[2], .int);
                    const size = try b.arithImm(.mul, count.v, @intCast(element.size));
                    _ = try b.callC("memset", &.{ dst.v, byte.v, size }, .i64);
                }
            },
        }
        try b.afterCall(call);
    }

    /// Goes on after a call of an intrinsic: to the block it returns to, or nowhere when it does not return.
    fn afterCall(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!void {
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    // ---- SIMD, lane by lane -----------------------------------------------------------------------------------------

    /// The SIMD intrinsics built from scalar operations on the lanes (`Lanes`).
    const SimdOp = enum {
        simd_eq,
        simd_ne,
        simd_lt,
        simd_le,
        simd_gt,
        simd_ge,
        simd_and,
        simd_or,
        simd_xor,
        simd_add,
        simd_sub,
        simd_mul,
        simd_div,
        simd_rem,
        simd_neg,
        simd_fabs,
        simd_minimum_number_nsz,
        simd_maximum_number_nsz,
        simd_saturating_add,
        simd_saturating_sub,
        simd_shl,
        simd_shr,
        simd_cast,
        simd_as,
        simd_splat,
        simd_extract,
        simd_insert,
        simd_shuffle,
        simd_bitmask,
        simd_reduce_all,
        simd_reduce_any,
        simd_reduce_add_ordered,
        simd_reduce_add_unordered,
        simd_reduce_mul_ordered,
        simd_reduce_mul_unordered,
        simd_reduce_min,
        simd_reduce_max,
        simd_reduce_and,
        simd_reduce_or,
        simd_reduce_xor,
        simd_select,

        fn arity(op: SimdOp) usize {
            return switch (op) {
                .simd_cast, .simd_as, .simd_splat, .simd_bitmask, .simd_neg, .simd_fabs, .simd_reduce_all, .simd_reduce_any, .simd_reduce_add_unordered, .simd_reduce_mul_unordered, .simd_reduce_min, .simd_reduce_max, .simd_reduce_and, .simd_reduce_or, .simd_reduce_xor => 1,
                .simd_eq, .simd_ne, .simd_lt, .simd_le, .simd_gt, .simd_ge, .simd_and, .simd_or, .simd_xor, .simd_add, .simd_sub, .simd_mul, .simd_div, .simd_rem, .simd_minimum_number_nsz, .simd_maximum_number_nsz, .simd_saturating_add, .simd_saturating_sub, .simd_shl, .simd_shr, .simd_extract, .simd_reduce_add_ordered, .simd_reduce_mul_ordered => 2,
                .simd_insert, .simd_shuffle, .simd_select => 3,
            };
        }
    };

    /// The constants an operation uses for one lane or piece after another, each put in a register once: a constant
    /// of 64 bits is several instructions.
    const Made = struct {
        values: [8]u64 = undefined,
        regs: [8]VReg = undefined,
        len: usize = 0,

        fn get(made: *Made, b: *Body, value: u64) codegen.Error!VReg {
            for (made.values[0..made.len], made.regs[0..made.len]) |have, v| {
                if (have == value) return v;
            }
            const v = try b.constant(@bitCast(value));
            if (made.len < made.values.len) {
                made.values[made.len] = value;
                made.regs[made.len] = v;
                made.len += 1;
            }
            return v;
        }
    };

    /// The lanes of a vector in memory. The address is put in a register here, once for all the lanes. A packed
    /// vector whose lane count is no power of two has the layout of an aggregate and the lanes of its type
    /// (`zrmir.simdLanes`): in memory it is its lanes one after another like any other vector, without the padding.
    fn lanesOf(b: *Body, place: Place, name: []const u8) codegen.Error!Lanes {
        const vector = zrmir.simdLanes(b.u.source, place.ty, place.layout) orelse {
            return b.unsupported("the intrinsic `{s}` of a value that is not a vector", .{name});
        };
        const stride: u64 = switch (vector.element.primitive) {
            .int => |int| switch (int.bits) {
                8, 16, 32, 64 => int.bits / bits_per_byte,
                else => return b.unsupported("the intrinsic `{s}` of lanes of {d} bits", .{ name, int.bits }),
            },
            .pointer => word,
            .float => |float| switch (float.format) {
                .f32 => 4,
                .f64 => 8,
                else => return b.unsupported("the intrinsic `{s}` of `{s}` lanes", .{ name, @tagName(float.format) }),
            },
            .bool => return b.malformed("a vector of booleans", .{}),
        };
        if (vector.count == 0 or vector.count > Lanes.max) return b.unsupported("the intrinsic `{s}` of {d} lanes", .{ name, vector.count });
        if (vector.count * stride > place.layout.size) return b.malformed("a vector of more lanes than its type has bytes for", .{});
        const base, const disp = try b.based(place.addr);
        return .{ .addr = .{ .base = .{ .vreg = base }, .disp = disp }, .element = vector.element, .count = vector.count, .stride = stride };
    }

    fn lanesIn(b: *Body, operand: *const schema.Operand, name: []const u8) codegen.Error!Lanes {
        return switch (try b.read(operand)) {
            .memory => |place| b.lanesOf(place, name),
            else => b.unsupported("the intrinsic `{s}` of a value that is not a vector", .{name}),
        };
    }

    /// How the lanes are integers: only moving their bits needs no such reading, so float lanes stop here.
    fn laneInt(b: *const Body, lanes: Lanes, name: []const u8) codegen.Error!IntInfo {
        return switch (lanes.element.primitive) {
            .int => |int| .{ .bits = int.bits, .signed = int.signed },
            .pointer => .{ .bits = word * bits_per_byte, .signed = false },
            else => b.unsupported("the intrinsic `{s}` of float lanes", .{name}),
        };
    }

    /// Every lane in a register, read as `kind`: the lanes' own type extends them as it is signed or not, `Lanes.raw`
    /// leaves the bits above a lane 0. All of them are read before any is written, since the destination of an
    /// operation may be one of its operands.
    fn loadLanes(b: *Body, lanes: Lanes, kind: schema.Scalar) codegen.Error![]VReg {
        const out = try b.u.arena.alloc(VReg, @intCast(lanes.count));
        for (out, 0..) |*v, lane| v.* = (try b.loadScalar(lanes.at(lane), kind)).v;
        return out;
    }

    /// Stores the low bits of `v` as a lane.
    fn storeLane(b: *Body, lanes: Lanes, lane: u64, v: VReg) codegen.Error!void {
        try b.storeScalar(.{ .v = v, .kind = lanes.raw() }, lanes.at(lane), lanes.raw());
    }

    /// A piece of a vector as the bits it holds, the bits of the register above it 0.
    fn loadPiece(b: *Body, lanes: Lanes, piece: Pieces.Piece) codegen.Error!VReg {
        return (try b.loadScalar(lanes.addr.offset(piece.at), unsignedOf(piece.bytes))).v;
    }

    fn storePiece(b: *Body, lanes: Lanes, piece: Pieces.Piece, v: VReg) codegen.Error!void {
        const kind = unsignedOf(piece.bytes);
        try b.storeScalar(.{ .v = v, .kind = kind }, lanes.addr.offset(piece.at), kind);
    }

    fn sameLanes(b: *const Body, x: Lanes, y: Lanes, name: []const u8) codegen.Error!void {
        if (x.count != y.count or x.stride != y.stride) return b.malformed("`{s}` of vectors whose lanes differ", .{name});
    }

    /// All ones where `x cond y` and 0 where not, for an order of lanes that `info` describes and the registers hold
    /// extended.
    fn laneOrder(b: *Body, made: *Made, op: SimdOp, x: VReg, y: VReg, info: IntInfo) codegen.Error!VReg {
        if (info.bits < 64) {
            // Neither difference of two values of fewer than 64 bits overflows, so the sign of one is the order.
            const yes = switch (op) {
                .simd_lt, .simd_ge => try b.arith(.sub, x, y),
                else => try b.arith(.sub, y, x),
            };
            const mask = try b.arith(.sar, yes, try made.get(b, 63));
            return switch (op) {
                .simd_lt, .simd_gt => mask,
                else => b.arith(.xor, mask, try made.get(b, std.math.maxInt(u64))),
            };
        }
        const cond: ir.CondCode = switch (op) {
            .simd_lt => if (info.signed) .lt else .ult,
            .simd_le => if (info.signed) .le else .ule,
            .simd_gt => if (info.signed) .gt else .ugt,
            else => if (info.signed) .ge else .uge,
        };
        return b.arith(.sub, try made.get(b, 0), try b.compare(cond, x, y));
    }

    /// The sign bit of a lane read as its bits (`Lanes.raw`): 0 or 1. It is what tells a true lane of a mask from a
    /// false one, as in rustc's own code generators.
    fn laneSign(b: *Body, made: *Made, raw: VReg, bits: u32) codegen.Error!VReg {
        return b.arith(.shr, raw, try made.get(b, bits - 1));
    }

    /// 1 for a register that is not 0, 0 for one that is: a value or its negation has the top bit unless it is 0.
    fn nonZero(b: *Body, made: *Made, v: VReg) codegen.Error!VReg {
        const either = try b.arith(.@"or", v, try b.arith(.sub, try made.get(b, 0), v));
        return b.arith(.shr, either, try made.get(b, 63));
    }

    /// The value of an operand that is an integer constant of at most a register, null for any other operand.
    fn constantInt(b: *const Body, operand: *const schema.Operand) ?u64 {
        const memory = switch (operand.*) {
            .constant => |*c| switch (c.value) {
                .memory => |*memory| memory,
                .zero_sized => return null,
            },
            else => return null,
        };
        const size = memory.bytes.len / 2;
        if (memory.relocs.len != 0 or size == 0 or size > word or std.mem.count(u8, memory.bytes, "__") != 0) return null;
        return consts.integerOf(b.u.source, memory, 0, size)[0];
    }

    /// Where the lane an index operand names is: at a constant offset when the index is a constant (rustc asks for
    /// one), computed otherwise.
    fn laneAt(b: *Body, lanes: Lanes, index: *const schema.Operand, name: []const u8) codegen.Error!Addr {
        if (b.constantInt(index)) |lane| {
            if (lane >= lanes.count) return b.malformed("`{s}` of lane {d} of {d}", .{ name, lane, lanes.count });
            return lanes.at(lane);
        }
        const lane = try b.scalarOf(index, .int);
        const base, const disp = try b.based(lanes.addr);
        const moved = try b.arith(.add, base, try b.arithImm(.mul, lane.v, @intCast(lanes.stride)));
        return .{ .base = .{ .vreg = moved }, .disp = disp };
    }

    /// Elementwise float arithmetic. The scalar operator already has Rust's rounding, and the store keeps the bits.
    fn floatLaneBin(b: *Body, op: SimdOp, x: Lanes, y: Lanes, out: Lanes, into: Place, name: []const u8) codegen.Error!void {
        if (!isFloat(y.element) or !std.meta.eql(x.element.primitive, y.element.primitive) or !std.meta.eql(x.element.primitive, out.element.primitive)) {
            return b.malformed("`{s}` of vectors whose lanes differ", .{name});
        }
        const how: schema.BinOp = switch (op) {
            .simd_add => .add,
            .simd_sub => .sub,
            .simd_mul => .mul,
            .simd_div => .div,
            .simd_rem => .rem,
            else => unreachable,
        };
        const xs = try b.loadLanes(x, x.element);
        const ys = try b.loadLanes(y, y.element);
        for (xs, ys, 0..) |l, r, lane| {
            const value = try b.binary(how, .{ .v = l, .kind = x.element }, .{ .v = r, .kind = y.element }, into);
            try b.storeScalar(value, out.at(lane), out.element);
        }
    }

    /// A float comparison as the integer mask rustc's backends write: `!0` where it holds and `0` where it does not.
    /// A NaN makes every ordered comparison and equality false, which is what `fcmp` already does.
    fn floatLaneCmp(b: *Body, made: *Made, op: SimdOp, x: Lanes, y: Lanes, out: Lanes, into: Place, name: []const u8) codegen.Error!void {
        if (!isFloat(y.element) or !std.meta.eql(x.element.primitive, y.element.primitive) or out.element.primitive != .int) {
            return b.malformed("`{s}` of vectors whose lanes differ", .{name});
        }
        const how: schema.BinOp = switch (op) {
            .simd_eq => .eq,
            .simd_ne => .ne,
            .simd_lt => .lt,
            .simd_le => .le,
            .simd_gt => .gt,
            .simd_ge => .ge,
            else => unreachable,
        };
        const xs = try b.loadLanes(x, x.element);
        const ys = try b.loadLanes(y, y.element);
        for (xs, ys, 0..) |l, r, lane| {
            const bit = try b.binary(how, .{ .v = l, .kind = x.element }, .{ .v = r, .kind = y.element }, into);
            // `0 - 1` is all ones in the register; the store keeps a lane of them.
            const mask = try b.arith(.sub, try made.get(b, 0), bit.v);
            try b.storeLane(out, lane, mask);
        }
    }

    /// IEEE 754-2019 `minimumNumber` / `maximumNumber`. Equal lanes (including opposite zeros) keep `y` for a
    /// minimum and `x` for a maximum; the intrinsic allows either. A NaN loses to a number, and two NaNs stay NaN.
    fn floatNumber(b: *Body, x: VReg, y: VReg, kind: schema.Scalar, minimum: bool) codegen.Error!Value {
        const t = try b.tyOf(kind);
        const zero = try b.constant(0);
        const x_ordered = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .eq, .ty = t.asIr(), .dst = x_ordered, .a = x, .b = x } });
        const result = b.vreg();
        const x_nan = b.label();
        const check_y = b.label();
        const y_nan = b.label();
        const ordered = b.label();
        const take_x = b.label();
        const take_y = b.label();
        const join = b.label();
        try b.goIf(.eq, x_ordered, zero, x_nan, check_y);
        try b.bind(x_nan);
        try b.emit(.{ .copy = .{ .dst = result, .src = y } });
        try b.goTo(join);
        try b.bind(check_y);
        const y_ordered = b.vreg();
        try b.emit(.{ .fcmp = .{ .cond = .eq, .ty = t.asIr(), .dst = y_ordered, .a = y, .b = y } });
        try b.goIf(.eq, y_ordered, zero, y_nan, ordered);
        try b.bind(y_nan);
        try b.emit(.{ .copy = .{ .dst = result, .src = x } });
        try b.goTo(join);
        try b.bind(ordered);
        const less = b.vreg();
        // `x < y`. Equal lanes keep `y` for a minimum and `x` for a maximum; either is allowed.
        try b.emit(.{ .fcmp = .{ .cond = .lt, .ty = t.asIr(), .dst = less, .a = x, .b = y } });
        try b.goIf(.ne, less, zero, take_x, take_y);
        try b.bind(take_x);
        try b.emit(.{ .copy = .{ .dst = result, .src = if (minimum) x else y } });
        try b.goTo(join);
        try b.bind(take_y);
        try b.emit(.{ .copy = .{ .dst = result, .src = if (minimum) y else x } });
        try b.goTo(join);
        try b.bind(join);
        return .{ .v = result, .kind = kind };
    }

    /// Absolute value by clearing the sign bit. zjit has no move between a float register and an integer one, so the
    /// bit is cleared in memory, the same way negation flips it.
    fn floatAbs(b: *Body, value: Value) codegen.Error!Value {
        const t = try b.tyOf(value.kind);
        const scratch = try b.slot(word, word);
        const base, const disp = try b.based(scratch);
        const as_float: Access = .{ .ty = t.asIr() };
        const as_bits: Access = if (t == .f32) .{ .width = .w32 } else .word;
        try b.store(as_float, base, disp, value.v);
        const bits = b.vreg();
        try b.load(bits, as_bits, base, disp);
        const cleared = try b.arithImm(.@"and", bits, if (t == .f32) ~@as(i64, f32_sign) else ~f64_sign);
        try b.store(as_bits, base, disp, cleared);
        const v = b.vreg();
        try b.load(v, as_float, base, disp);
        return .{ .v = v, .kind = value.kind };
    }

    /// A reduction across lanes, left to right. Ordered forms start from the extra scalar; unordered forms start from
    /// the first lane. Left to right is one legal order for the unordered forms.
    fn reduceLanes(b: *Body, op: SimdOp, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const x = try b.lanesIn(&call.args[0], name);
        const destination = try b.placeOf(&call.destination);
        const kind = try b.scalarAt(destination, "a reduction");
        if (!std.meta.eql(kind.primitive, x.element.primitive)) return b.malformed("`{s}` changes the lane type", .{name});
        const ordered = switch (op) {
            .simd_reduce_add_ordered, .simd_reduce_mul_ordered => true,
            else => false,
        };
        const how: schema.BinOp = switch (op) {
            .simd_reduce_add_ordered, .simd_reduce_add_unordered => .add,
            else => .mul,
        };
        if (!isFloat(kind)) _ = try b.laneInt(x, name);
        const loaded = try b.loadLanes(x, x.element);
        var acc: Value = if (ordered) start: {
            const start = try b.scalarOf(&call.args[1], null);
            if (!std.meta.eql(start.kind.primitive, kind.primitive)) return b.malformed("`{s}` changes the lane type", .{name});
            break :start start;
        } else .{ .v = loaded[0], .kind = kind };
        const from: usize = if (ordered) 0 else 1;
        for (loaded[from..]) |lane| acc = try b.binary(how, acc, .{ .v = lane, .kind = kind }, destination);
        try b.write(destination, .{ .scalar = acc });
    }

    /// The least or greatest lane. Float lanes stay refused: their minimum is `simd_minimum_number_nsz`, not this.
    fn reduceExtreme(b: *Body, op: SimdOp, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const x = try b.lanesIn(&call.args[0], name);
        const info = try b.laneInt(x, name);
        const destination = try b.placeOf(&call.destination);
        const kind = try b.scalarAt(destination, "a reduction");
        if (!std.meta.eql(kind.primitive, x.element.primitive)) return b.malformed("`{s}` changes the lane type", .{name});
        const cond: ir.CondCode = switch (op) {
            .simd_reduce_min => if (info.signed) .lt else .ult,
            else => if (info.signed) .gt else .ugt,
        };
        const loaded = try b.loadLanes(x, x.element);
        var acc = loaded[0];
        var made: Made = .{};
        for (loaded[1..]) |lane| {
            const take = try b.compare(cond, lane, acc);
            const mask = try b.arith(.sub, try made.get(b, 0), take);
            acc = try b.arith(.xor, acc, try b.arith(.@"and", try b.arith(.xor, lane, acc), mask));
        }
        try b.write(destination, .{ .scalar = .{ .v = acc, .kind = kind } });
    }

    fn reduceBits(b: *Body, op: SimdOp, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const x = try b.lanesIn(&call.args[0], name);
        _ = try b.laneInt(x, name);
        const destination = try b.placeOf(&call.destination);
        const kind = try b.scalarAt(destination, "a reduction");
        if (!std.meta.eql(kind.primitive, x.element.primitive)) return b.malformed("`{s}` changes the lane type", .{name});
        const how: ir.Arith = switch (op) {
            .simd_reduce_and => .@"and",
            .simd_reduce_or => .@"or",
            else => .xor,
        };
        const loaded = try b.loadLanes(x, x.element);
        var acc = loaded[0];
        for (loaded[1..]) |lane| acc = try b.arith(how, acc, lane);
        try b.write(destination, .{ .scalar = .{ .v = acc, .kind = kind } });
    }

    /// A SIMD intrinsic zjit has no vector form for (or none for these lanes), from scalar operations: a register of
    /// lanes at a time (`Pieces`) where the operation allows it, a lane at a time where it does not.
    fn simdByLanes(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const op = std.meta.stringToEnum(SimdOp, name) orelse return b.unsupported("the intrinsic `{s}`", .{name});
        const args = call.args;
        if (args.len != op.arity()) return b.malformed("`{s}` is passed {d} values", .{ name, args.len });
        const destination = try b.placeOf(&call.destination);
        var made: Made = .{};
        switch (op) {
            // In the two vectors xored a lane is not 0 where they differ. Adding the largest value without the sign
            // bit to such a lane without its sign bit carries into the sign bit unless the rest of the lane is 0, and
            // never out of the lane; with the sign bit of the lane itself, that bit says the lanes differ. Moved to
            // the bottom of the lane and multiplied by all the bits of a lane, it is the mask.
            .simd_eq, .simd_ne => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (isFloat(x.element)) {
                    try b.floatLaneCmp(&made, op, x, y, out, destination, name);
                } else {
                    _ = try b.laneInt(x, name);
                    var pieces: Pieces = .{ .total = x.bytes() };
                    while (pieces.next()) |piece| {
                        const signs = everyLane(piece.bytes, x.stride, x.bits() - 1);
                        const rest = try made.get(b, piece.all() ^ signs);
                        const differ = try b.arith(.xor, try b.loadPiece(x, piece), try b.loadPiece(y, piece));
                        const carried = try b.arith(.add, try b.arith(.@"and", differ, rest), rest);
                        const signed = try b.arith(.@"and", try b.arith(.@"or", carried, differ), try made.get(b, signs));
                        const low = try b.arith(.shr, signed, try made.get(b, x.bits() - 1));
                        const mask = try b.arith(.mul, low, try made.get(b, x.all()));
                        try b.storePiece(out, piece, if (op == .simd_ne) mask else try b.arith(.xor, mask, try made.get(b, std.math.maxInt(u64))));
                    }
                }
            },
            .simd_lt, .simd_le, .simd_gt, .simd_ge => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (isFloat(x.element)) {
                    try b.floatLaneCmp(&made, op, x, y, out, destination, name);
                } else {
                    const info = try b.laneInt(x, name);
                    const xs = try b.loadLanes(x, x.element);
                    const ys = try b.loadLanes(y, y.element);
                    for (xs, ys, 0..) |l, r, lane| try b.storeLane(out, lane, try b.laneOrder(&made, op, l, r, info));
                }
            },
            // Bits have no lanes.
            .simd_and, .simd_or, .simd_xor => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                const how: ir.Arith = switch (op) {
                    .simd_and => .@"and",
                    .simd_or => .@"or",
                    else => .xor,
                };
                var pieces: Pieces = .{ .total = x.bytes() };
                while (pieces.next()) |piece| {
                    try b.storePiece(out, piece, try b.arith(how, try b.loadPiece(x, piece), try b.loadPiece(y, piece)));
                }
            },
            // The store keeps the bits of the lane, which is what wrapping arithmetic leaves. A shift by the bits of
            // the lane or more is undefined. Float add/sub/mul use the scalar operator instead of this integer path.
            .simd_add, .simd_sub, .simd_mul, .simd_shl, .simd_shr => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (isFloat(x.element)) {
                    if (op == .simd_shl or op == .simd_shr) return b.unsupported("the intrinsic `{s}` of float lanes", .{name});
                    try b.floatLaneBin(op, x, y, out, destination, name);
                } else {
                    const info = try b.laneInt(x, name);
                    const how: ir.Arith = switch (op) {
                        .simd_add => .add,
                        .simd_sub => .sub,
                        .simd_mul => .mul,
                        .simd_shl => .shl,
                        else => if (info.signed) .sar else .shr,
                    };
                    const xs = try b.loadLanes(x, x.element);
                    const ys = try b.loadLanes(y, y.element);
                    for (xs, ys, 0..) |l, r, lane| try b.storeLane(out, lane, try b.arith(how, l, r));
                }
            },
            // Between integers both are `as`: the register holds the lane extended as its type is signed or not, and
            // the store keeps as many bits as the new lane has. A float uses the scalar conversion. `simd_cast` of a
            // float out of range is undefined; saturating, which is what `simd_as` and Rust's `as` do, is one result.
            .simd_cast, .simd_as => {
                const x = try b.lanesIn(&args[0], name);
                const out = try b.lanesOf(destination, name);
                if (x.count != out.count) return b.malformed("`{s}` of vectors whose lanes differ", .{name});
                const from_float = isFloat(x.element);
                const to_float = isFloat(out.element);
                if (!from_float and !to_float) {
                    _ = try b.laneInt(x, name);
                    _ = try b.laneInt(out, name);
                    for (try b.loadLanes(x, x.element), 0..) |v, lane| try b.storeLane(out, lane, v);
                } else if (from_float and to_float) {
                    for (0..@intCast(x.count)) |lane| {
                        const value = try b.loadScalar(x.at(lane), x.element);
                        const converted = if (std.meta.eql(x.element.primitive, out.element.primitive)) value.v else converted: {
                            const v = b.vreg();
                            try b.emit(.{ .cvt = .{ .to = (try b.tyOf(out.element)).asIr(), .from = (try b.tyOf(value.kind)).asIr(), .dst = v, .src = value.v } });
                            break :converted v;
                        };
                        try b.storeScalar(.{ .v = converted, .kind = out.element }, out.at(lane), out.element);
                    }
                } else if (from_float) {
                    _ = try b.laneInt(out, name);
                    for (0..@intCast(x.count)) |lane| {
                        const value = try b.loadScalar(x.at(lane), x.element);
                        try b.storeLane(out, lane, try b.floatToInt(value, out.element));
                    }
                } else {
                    _ = try b.laneInt(x, name);
                    for (0..@intCast(x.count)) |lane| {
                        const value = try b.loadScalar(x.at(lane), x.element);
                        const converted = try b.intToFloat(value, out.element);
                        try b.storeScalar(.{ .v = converted, .kind = out.element }, out.at(lane), out.element);
                    }
                }
            },
            .simd_splat => {
                const value = try b.scalarOf(&args[0], null);
                const out = try b.lanesOf(destination, name);
                if (isFloat(value.kind)) {
                    for (0..@intCast(out.count)) |lane| try b.storeScalar(value, out.at(lane), out.element);
                } else {
                    // A register of the lane again and again: its bits times a 1 at the bottom of every lane.
                    var all = value.v;
                    if (out.bits() < 64) {
                        const lane = try b.arith(.@"and", value.v, try made.get(b, out.all()));
                        all = try b.arith(.mul, lane, try made.get(b, everyLane(word, out.stride, 0)));
                    }
                    var pieces: Pieces = .{ .total = out.bytes() };
                    while (pieces.next()) |piece| try b.storePiece(out, piece, all);
                }
            },
            .simd_extract => {
                const x = try b.lanesIn(&args[0], name);
                const value = try b.loadScalar(try b.laneAt(x, &args[1], name), x.element);
                try b.write(destination, .{ .scalar = .{ .v = value.v, .kind = try b.scalarAt(destination, "a lane") } });
            },
            .simd_insert => {
                const x = try b.lanesIn(&args[0], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, out, name);
                const value = try b.scalarOf(&args[2], null);
                var pieces: Pieces = .{ .total = x.bytes() };
                while (pieces.next()) |piece| try b.storePiece(out, piece, try b.loadPiece(x, piece));
                try b.storeScalar(value, try b.laneAt(out, &args[1], name), out.element);
            },
            // Lane `i` of the result is lane `indices[i]` of the two vectors end to end. Lanes that follow one another
            // in a vector and in the result are moved together, as pieces.
            .simd_shuffle => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                if (out.stride != x.stride) return b.malformed("`{s}` of vectors whose lanes differ", .{name});
                const indices = switch (args[2]) {
                    .constant => |*c| switch (c.value) {
                        .memory => |*memory| memory,
                        .zero_sized => return b.unsupported("`{s}` with indices that are not a constant in memory", .{name}),
                    },
                    else => return b.unsupported("`{s}` with indices that are not a constant in memory", .{name}),
                };
                const index_bytes = @sizeOf(u32);
                // The indices are a vector themselves, which rustc pads to a power of two where its lane count is
                // none: only the bytes of the indices have to be there.
                const index_digits = 2 * out.count * index_bytes;
                if (indices.relocs.len != 0 or indices.bytes.len < index_digits or std.mem.count(u8, indices.bytes[0..@intCast(index_digits)], "__") != 0) {
                    return b.malformed("`{s}` with indices that are not {d} of 32 bits", .{ name, out.count });
                }
                const from = try b.u.arena.alloc(u64, @intCast(out.count));
                for (from, 0..) |*index, lane| {
                    index.* = consts.integerOf(b.u.source, indices, lane * index_bytes, index_bytes)[0];
                    if (index.* >= 2 * x.count) return b.malformed("`{s}` of lane {d} of {d}", .{ name, index.*, 2 * x.count });
                }
                // Every lane is read before any is written: the result may be one of the vectors.
                const Moved = struct { v: VReg, to: Pieces.Piece };
                const moved = try b.u.arena.alloc(Moved, @intCast(out.count));
                var moves: usize = 0;
                var lane: u64 = 0;
                while (lane < out.count) {
                    const first = from[@intCast(lane)];
                    const source = if (first < x.count) x else y;
                    const start = if (first < x.count) first else first - x.count;
                    var run: u64 = 1;
                    while (lane + run < out.count and start + run < x.count and from[@intCast(lane + run)] == first + run) run += 1;
                    var pieces: Pieces = .{ .total = run * x.stride };
                    while (pieces.next()) |piece| : (moves += 1) {
                        const at: Pieces.Piece = .{ .at = start * x.stride + piece.at, .bytes = piece.bytes };
                        moved[moves] = .{ .v = try b.loadPiece(source, at), .to = .{ .at = lane * x.stride + piece.at, .bytes = piece.bytes } };
                    }
                    lane += run;
                }
                for (moved[0..moves]) |move| try b.storePiece(out, move.to, move.v);
            },
            // Bit `i` of the result is the sign bit of lane `i`; the result is an integer or an array of bytes. The
            // sign bits of a piece times a 1 at every multiple of a lane less a bit put the bit of lane `i` of its `k`
            // lanes at `i` above the last bit of the piece but `k`: no two of the products meet, so nothing carries.
            .simd_bitmask => {
                const x = try b.lanesIn(&args[0], name);
                if (destination.layout.size * bits_per_byte < x.count or destination.layout.size > word) {
                    return b.malformed("`{s}` of {d} lanes into {d} bytes", .{ name, x.count, destination.layout.size });
                }
                var mask: ?VReg = null;
                var pieces: Pieces = .{ .total = x.bytes() };
                while (pieces.next()) |piece| {
                    const lanes = piece.bytes / x.stride;
                    const loaded = try b.loadPiece(x, piece);
                    var bits = if (lanes == 1) try b.laneSign(&made, loaded, x.bits()) else gathered: {
                        var gather: u64 = 0;
                        for (0..@intCast(lanes)) |lane| gather |= @as(u64, 1) << @intCast(lane * (x.bits() - 1));
                        const signs = try b.arith(.@"and", loaded, try made.get(b, everyLane(piece.bytes, x.stride, x.bits() - 1)));
                        const high = try b.arith(.mul, signs, try made.get(b, gather));
                        const low = try b.arith(.shr, high, try made.get(b, piece.bytes * bits_per_byte - lanes));
                        // A piece of a whole register has nothing above its last bit; a smaller one has other products.
                        break :gathered if (piece.bytes == word) low else try b.arith(.@"and", low, try made.get(b, (@as(u64, 1) << @intCast(lanes)) - 1));
                    };
                    if (piece.at != 0) bits = try b.arith(.shl, bits, try made.get(b, piece.at / x.stride));
                    mask = if (mask) |sofar| try b.arith(.@"or", sofar, bits) else bits;
                }
                switch (destination.layout.repr) {
                    .scalar => |repr| try b.write(destination, .{ .scalar = .{ .v = mask.?, .kind = repr.scalar } }),
                    else => for (0..@intCast(destination.layout.size)) |byte| {
                        const part = if (byte == 0) mask.? else try b.arith(.shr, mask.?, try made.get(b, byte * bits_per_byte));
                        try b.storeScalar(.{ .v = part, .kind = unsignedOf(1) }, destination.addr.offset(byte), unsignedOf(1));
                    },
                }
            },
            // The pieces anded or ored, then the sign bits of the lanes: all of them for `all`, any for `any`. A piece
            // smaller than a register counts as true above its lanes for `all`.
            .simd_reduce_all, .simd_reduce_any => {
                const x = try b.lanesIn(&args[0], name);
                const kind = try b.scalarAt(destination, "a reduction of a mask");
                if (kind.primitive != .bool) return b.malformed("`{s}` returns a non-boolean", .{name});
                var folded: ?VReg = null;
                var pieces: Pieces = .{ .total = x.bytes() };
                while (pieces.next()) |piece| {
                    var loaded = try b.loadPiece(x, piece);
                    if (op == .simd_reduce_all and piece.bytes < word) loaded = try b.arith(.@"or", loaded, try made.get(b, ~piece.all()));
                    folded = if (folded) |sofar| try b.arith(if (op == .simd_reduce_all) .@"and" else .@"or", sofar, loaded) else loaded;
                }
                const signs = try made.get(b, everyLane(word, x.stride, x.bits() - 1));
                var wrong = try b.arith(.@"and", folded.?, signs);
                if (op == .simd_reduce_all) wrong = try b.arith(.xor, wrong, signs);
                var result = try b.nonZero(&made, wrong);
                if (op == .simd_reduce_all) result = try b.arith(.xor, result, try made.get(b, 1));
                try b.write(destination, .{ .scalar = .{ .v = result, .kind = kind } });
            },
            .simd_div, .simd_rem => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (isFloat(x.element)) {
                    try b.floatLaneBin(op, x, y, out, destination, name);
                } else {
                    _ = try b.laneInt(x, name);
                    const how: schema.BinOp = if (op == .simd_div) .div else .rem;
                    const xs = try b.loadLanes(x, x.element);
                    const ys = try b.loadLanes(y, y.element);
                    for (xs, ys, 0..) |l, r, lane| {
                        const value = try b.binary(how, .{ .v = l, .kind = x.element }, .{ .v = r, .kind = y.element }, destination);
                        try b.storeLane(out, lane, value.v);
                    }
                }
            },
            .simd_neg => {
                const x = try b.lanesIn(&args[0], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, out, name);
                const xs = try b.loadLanes(x, x.element);
                if (isFloat(x.element)) {
                    if (!std.meta.eql(x.element.primitive, out.element.primitive)) return b.malformed("`{s}` of vectors whose lanes differ", .{name});
                    for (xs, 0..) |l, lane| {
                        const value = try b.unary(.neg, .{ .v = l, .kind = x.element });
                        try b.storeScalar(value, out.at(lane), out.element);
                    }
                } else {
                    _ = try b.laneInt(x, name);
                    const zero = try b.constant(0);
                    for (xs, 0..) |l, lane| try b.storeLane(out, lane, try b.arith(.sub, zero, l));
                }
            },
            .simd_fabs => {
                const x = try b.lanesIn(&args[0], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, out, name);
                if (!isFloat(x.element) or !std.meta.eql(x.element.primitive, out.element.primitive)) {
                    return b.unsupported("the intrinsic `{s}` of lanes that are not floats", .{name});
                }
                for (try b.loadLanes(x, x.element), 0..) |l, lane| {
                    const value = try b.floatAbs(.{ .v = l, .kind = x.element });
                    try b.storeScalar(value, out.at(lane), out.element);
                }
            },
            .simd_minimum_number_nsz, .simd_maximum_number_nsz => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (!isFloat(x.element) or !std.meta.eql(x.element.primitive, y.element.primitive) or !std.meta.eql(x.element.primitive, out.element.primitive)) {
                    return b.unsupported("the intrinsic `{s}` of lanes that are not floats", .{name});
                }
                const xs = try b.loadLanes(x, x.element);
                const ys = try b.loadLanes(y, y.element);
                for (xs, ys, 0..) |l, r, lane| {
                    const value = try b.floatNumber(l, r, x.element, op == .simd_minimum_number_nsz);
                    try b.storeScalar(value, out.at(lane), out.element);
                }
            },
            .simd_saturating_add, .simd_saturating_sub => {
                const x = try b.lanesIn(&args[0], name);
                const y = try b.lanesIn(&args[1], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                _ = try b.laneInt(x, name);
                const how: schema.BinOp = if (op == .simd_saturating_add) .add else .sub;
                const xs = try b.loadLanes(x, x.element);
                const ys = try b.loadLanes(y, y.element);
                for (xs, ys, 0..) |l, r, lane| {
                    const value = try b.saturating(how, .{ .v = l, .kind = x.element }, .{ .v = r, .kind = y.element });
                    try b.storeLane(out, lane, value.v);
                }
            },
            .simd_reduce_add_ordered, .simd_reduce_add_unordered, .simd_reduce_mul_ordered, .simd_reduce_mul_unordered => {
                try b.reduceLanes(op, call, name);
            },
            .simd_reduce_min, .simd_reduce_max => try b.reduceExtreme(op, call, name),
            .simd_reduce_and, .simd_reduce_or, .simd_reduce_xor => try b.reduceBits(op, call, name),
            // A lane of the first vector where the mask's lane is true, of the second where it is not.
            .simd_select => {
                const mask = try b.lanesIn(&args[0], name);
                const x = try b.lanesIn(&args[1], name);
                const y = try b.lanesIn(&args[2], name);
                const out = try b.lanesOf(destination, name);
                try b.sameLanes(x, y, name);
                try b.sameLanes(x, out, name);
                if (mask.count != x.count) return b.malformed("`{s}` of vectors whose lanes differ", .{name});
                const ms = try b.loadLanes(mask, mask.raw());
                const xs = try b.loadLanes(x, x.raw());
                const ys = try b.loadLanes(y, y.raw());
                for (ms, xs, ys, 0..) |m, l, r, lane| {
                    // `r` where the mask is 0, and `r ^ (l ^ r)`, which is `l`, where it is all ones.
                    const all = try b.arith(.sub, try made.get(b, 0), try b.laneSign(&made, m, mask.bits()));
                    try b.storeLane(out, lane, try b.arith(.xor, r, try b.arith(.@"and", try b.arith(.xor, l, r), all)));
                }
            },
        }
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    /// The two operands of a NEON intrinsic on sixteen bytes, and where its result goes.
    fn neonBytes(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error![3]Lanes {
        if (call.args.len != 2) return b.malformed("`{s}` is passed {d} values", .{ name, call.args.len });
        const x = try b.lanesIn(&call.args[0], name);
        const y = try b.lanesIn(&call.args[1], name);
        const out = try b.lanesOf(try b.placeOf(&call.destination), name);
        for ([_]Lanes{ x, y, out }) |lanes| {
            if (lanes.count != 16 or lanes.stride != 1) return b.malformed("`{s}` of a vector that is not sixteen bytes", .{name});
        }
        return .{ x, y, out };
    }

    /// `vpmaxq_u8`: the larger of each two neighbouring bytes, of the first vector and then of the second.
    fn neonPairwiseMax(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const x, const y, const out = try b.neonBytes(call, name);
        const xs = try b.loadLanes(x, x.raw());
        const ys = try b.loadLanes(y, y.raw());
        var made: Made = .{};
        const half = out.count / 2;
        for (0..@intCast(out.count)) |lane| {
            const from = if (lane < half) xs else ys;
            const l = from[2 * (lane % half)];
            const r = from[2 * (lane % half) + 1];
            // All ones where `l < r`: bytes, so the difference keeps its sign.
            const less = try b.arith(.sar, try b.arith(.sub, l, r), try made.get(b, 63));
            try b.storeLane(out, lane, try b.arith(.xor, l, try b.arith(.@"and", try b.arith(.xor, l, r), less)));
        }
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    /// `vqdmulh(q)_s16` / `vqdmulh(q)_s32`: in each lane, the high half of twice the product of the two signed lanes,
    /// `(x * y) >> (bits - 1)`. Only `MIN * MIN` goes past the lane, and saturates to `MAX`.
    fn neonDoublingMulHigh(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        if (call.args.len != 2) return b.malformed("`{s}` is passed {d} values", .{ name, call.args.len });
        const x = try b.lanesIn(&call.args[0], name);
        const y = try b.lanesIn(&call.args[1], name);
        const out = try b.lanesOf(try b.placeOf(&call.destination), name);
        try b.sameLanes(x, y, name);
        try b.sameLanes(x, out, name);
        if (x.stride != 2 and x.stride != 4) return b.malformed("`{s}` of lanes that are neither 16 nor 32 bits", .{name});
        // Both lanes extended as signed, so their product, of at most 62 bits and a sign, fits a register.
        const signed: schema.Scalar = .{ .primitive = .{ .int = .{ .bits = x.bits(), .signed = true } }, .valid_range = null };
        const xs = try b.loadLanes(x, signed);
        const ys = try b.loadLanes(y, signed);
        var made: Made = .{};
        const max = try made.get(b, (@as(u64, 1) << @intCast(x.bits() - 1)) - 1);
        for (xs, ys, 0..) |l, r, lane| {
            const high = try b.arith(.sar, try b.arith(.mul, l, r), try made.get(b, x.bits() - 1));
            // All ones where `high` is past `MAX`; then `high ^ (high ^ MAX)`, which is `MAX`.
            const over = try b.arith(.sar, try b.arith(.sub, max, high), try made.get(b, 63));
            try b.storeLane(out, lane, try b.arith(.xor, high, try b.arith(.@"and", try b.arith(.xor, high, max), over)));
        }
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }

    /// `vqtbl1q_u8`: byte `i` of the result is the byte of the table that index `i` names, 0 for an index past it.
    fn neonTable(b: *Body, call: *const @FieldType(schema.TerminatorKind, "call"), name: []const u8) codegen.Error!void {
        const table, const indices, const out = try b.neonBytes(call, name);
        const base, const disp = try b.based(table.addr);
        var made: Made = .{};
        const found = try b.u.arena.alloc(VReg, @intCast(out.count));
        for (found, try b.loadLanes(indices, indices.raw())) |*v, index| {
            const within = try b.arith(.add, base, try b.arith(.@"and", index, try made.get(b, table.count - 1)));
            const byte = try b.loadScalar(.{ .base = .{ .vreg = within }, .disp = disp }, table.raw());
            // All ones for an index inside the table.
            const inside = try b.arith(.sar, try b.arith(.sub, index, try made.get(b, table.count)), try made.get(b, 63));
            v.* = try b.arith(.@"and", byte.v, inside);
        }
        for (found, 0..) |v, lane| try b.storeLane(out, lane, v);
        const target = call.target orelse return b.deadEnd();
        try b.jump(target);
    }
};

/// A place in the source that instructions come from: what a `loc` says.
const Position = struct {
    file: schema.FileId,
    line: u32,
    column: u32,

    fn eql(a: Position, b: Position) bool {
        return a.file == b.file and a.line == b.line and a.column == b.column;
    }
};

/// Which positions a body gives zjit as `loc`s, so that its line table has a row only where the position changes, as
/// LLVM's has. The position of a statement is said before its first instruction (`take`): a statement with none
/// says nothing, and the position of the next one takes its place; a position the instructions before were already
/// at is not said again. A block starts without a position: the one written before it need not run before it.
const Lines = struct {
    /// The position the last `loc` said.
    last: ?Position = null,
    /// The position of the statement being lowered, not said yet.
    pending: ?Position = null,

    fn statement(lines: *Lines, position: Position) void {
        lines.pending = position;
    }

    fn block(lines: *Lines) void {
        lines.last = null;
    }

    /// The position to say before the next instruction, if one is to be said.
    fn take(lines: *Lines) ?Position {
        const position = lines.pending orelse return null;
        lines.pending = null;
        if (lines.last) |last| if (last.eql(position)) return null;
        lines.last = position;
        return position;
    }
};

test Blocks {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: ir.Func = .init(arena);
    var blocks: Blocks = .{};
    const join = Ref.of(.label, 1);
    const first = Ref.of(.block, 0);
    const pad = Ref.of(.pad, 0);
    // Every jump here is written before the block it goes to.
    const entry = try f.addBlock(entry_name);
    try f.emit(entry, .{ .@"const" = .{ .dst = 0, .imm = 7 } });
    try f.emit(entry, .{ .call = .{ .dst = 1, .addr = 0, .args = &.{0}, .sym = try f.symbol("callee", false), .unwind = pad } });
    try f.emit(entry, .{ .cbr = .{ .cond = .eq, .a = 0, .b = 1, .then = join, .@"else" = first } });
    const b0 = try blocks.add(arena, &f, first);
    try f.emit(b0, .{ .addr = .{ .dst = 2, .sym = try f.symbol("data", true) } });
    try f.emit(b0, .{ .br = join });
    const z1 = try blocks.add(arena, &f, join);
    try f.emit(z1, .{ .ret = 0 });
    const p0 = try blocks.add(arena, &f, pad);
    try f.emit(p0, .{ .landingpad = .{ .dst = 3 } });
    try f.emit(p0, .{ .br = join });
    // A block is written once.
    try std.testing.expectError(error.DuplicateLabel, blocks.add(arena, &f, join));
    try std.testing.expectError(error.Syntax, blocks.add(arena, &f, ir.no_block));

    try blocks.resolve(&f, try personalityFirst(&f, "personality"));
    // The blocks are in the order they were written, each named by its kind and index.
    const names = [_][]const u8{ "entry", "b0", "z1", "p0" };
    for (names, f.blocks.items) |name, block| try std.testing.expectEqualStrings(name, block.name);
    const ops = f.blocks.items[entry].ops.items;
    try std.testing.expectEqual(p0, ops[1].call.unwind);
    try std.testing.expectEqual(z1, ops[2].cbr.then);
    try std.testing.expectEqual(b0, ops[2].cbr.@"else");
    try std.testing.expectEqual(z1, f.blocks.items[b0].ops.items[1].br);
    try std.testing.expectEqual(z1, f.blocks.items[p0].ops.items[1].br);
    // The personality routine is the first symbol, and the others follow it.
    try std.testing.expectEqual(0, f.personality);
    try std.testing.expectEqualStrings("personality", f.symbols.items[0].name);
    try std.testing.expectEqualStrings("callee", f.symbols.items[ops[1].call.sym].name);
    const data = f.symbols.items[f.blocks.items[b0].ops.items[0].addr.sym];
    try std.testing.expectEqualStrings("data", data.name);
    try std.testing.expect(data.direct);

    // What was built is what zjit reads from its text: written out and read back, it is written out the same.
    f.name = func_name;
    var written: std.ArrayList(u8) = .empty;
    try f.print(arena, &written);
    var read = try ir.parse(arena, written.items);
    defer read.deinit();
    var again: std.ArrayList(u8) = .empty;
    try read.print(arena, &again);
    try std.testing.expectEqualStrings(written.items, again.items);
    try std.testing.expectEqual(f.personality, read.personality);
    for (f.symbols.items, read.symbols.items) |built, parsed| {
        try std.testing.expectEqualStrings(built.name, parsed.name);
        try std.testing.expectEqual(built.direct, parsed.direct);
    }
}

test "Blocks.resolve refuses a jump to a block that was never written" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: ir.Func = .init(arena);
    var blocks: Blocks = .{};
    const entry = try f.addBlock(entry_name);
    try f.emit(entry, .{ .br = Ref.of(.label, 0) });
    try std.testing.expectError(error.UnknownLabel, blocks.resolve(&f, null));
    // Nor is there a block of another kind with the same index.
    _ = try blocks.add(arena, &f, Ref.of(.block, 0));
    try std.testing.expectError(error.UnknownLabel, blocks.resolve(&f, null));
    _ = try blocks.add(arena, &f, Ref.of(.label, 0));
    try blocks.resolve(&f, null);
    try std.testing.expectEqual(2, f.blocks.items[entry].ops.items[0].br);
}

test personalityFirst {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var f: ir.Func = .init(arena_state.allocator());
    _ = try f.symbol("a", false);
    _ = try f.symbol("b", true);
    // A function that also names its personality routine has it once.
    _ = try f.symbol("personality", true);
    _ = try f.symbol("c", false);
    const map = try personalityFirst(&f, "personality");
    try std.testing.expectEqualSlices(u32, &.{ 1, 2, 0, 3 }, map);
    const names = [_][]const u8{ "personality", "a", "b", "c" };
    for (names, f.symbols.items) |name, symbol| try std.testing.expectEqualStrings(name, symbol.name);
    try std.testing.expect(f.symbols.items[0].direct);
    try std.testing.expect(f.symbols.items[2].direct);
    try std.testing.expectEqual(0, f.personality);

    var bare: ir.Func = .init(arena_state.allocator());
    try std.testing.expectEqualSlices(u32, &.{}, try personalityFirst(&bare, "personality"));
    try std.testing.expectEqual(1, bare.symbols.items.len);
    try std.testing.expect(!bare.symbols.items[0].direct);
}

test Access {
    try std.testing.expectEqual(Access{ .width = .w8, .signed = true }, Access.int(1, true).?);
    try std.testing.expectEqual(Access{ .width = .w16 }, Access.int(2, false).?);
    try std.testing.expectEqual(Access{ .width = .w32, .signed = true }, Access.int(4, true).?);
    // A whole register is not extended, whatever the type says.
    try std.testing.expectEqual(Access.word, Access.int(8, true).?);
    try std.testing.expectEqual(null, Access.int(3, false));
    try std.testing.expectEqual(null, Access.int(16, false));
}

test Ref {
    // A label is its own reference, and no reference is `ir.no_block`.
    try std.testing.expectEqual(5, Ref.of(.label, 5));
    try std.testing.expect(Ref.of(.block, 5) != Ref.of(.label, 5));
    try std.testing.expect(Ref.of(.pad, 5) != Ref.of(.block, 5));
    try std.testing.expectEqual(Ref.Kind.none, @as(Ref, @bitCast(@as(u32, ir.no_block))).kind);
}

test Lines {
    const file: schema.FileId = @fromBackingInt(@intCast(0));
    const other: schema.FileId = @fromBackingInt(@intCast(1));
    const a: Position = .{ .file = file, .line = 3, .column = 5 };
    const b: Position = .{ .file = file, .line = 4, .column = 1 };
    var lines: Lines = .{};
    // Nothing to say before the first statement.
    try std.testing.expectEqual(null, lines.take());
    lines.statement(a);
    try std.testing.expectEqual(a, lines.take().?);
    // Said once for every instruction after it.
    try std.testing.expectEqual(null, lines.take());
    // A statement at the same position, from another span, says nothing new.
    lines.statement(a);
    try std.testing.expectEqual(null, lines.take());
    // A statement with no instructions is overtaken by the next one.
    lines.statement(b);
    lines.statement(a);
    try std.testing.expectEqual(null, lines.take());
    lines.statement(b);
    try std.testing.expectEqual(b, lines.take().?);
    // The same line and column in another file is another position.
    lines.statement(.{ .file = other, .line = 4, .column = 1 });
    try std.testing.expect(lines.take() != null);
    // A block says its position again.
    lines.block();
    lines.statement(b);
    try std.testing.expectEqual(b, lines.take().?);
}
