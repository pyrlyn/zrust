//! Lowers one MIR body into the LLVM function declared for it.
//!
//! Every local lives in memory, and every use reads or writes it there: a scalar is loaded and stored as one, anything
//! else is so many bytes, copied from place to place. The result is naive on purpose: it needs no analysis of the MIR
//! to be correct, and LLVM's `sroa` turns the memory into registers.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const schema = @import("../zrmir/schema.zig");
const abi = @import("abi.zig");
const array_subslice = @import("array_subslice.zig");
const attributes = @import("attributes.zig");
const consts = @import("consts.zig");
const debuginfo = @import("debuginfo.zig");
const enums = @import("enums.zig");
const globals = @import("globals.zig");
const intrinsics = @import("intrinsics.zig");
const Lowering = @import("module.zig").Lowering;
const rvalue = @import("rvalue.zig");
const types = @import("types.zig");

const Value = rvalue.Value;

pub fn lower(
    l: *const Lowering,
    item: *const schema.Function,
    name: []const u8,
    fn_abi: *const schema.FnAbi,
    value: llvm.LLVMValueRef,
) codegen.Error!void {
    if (llvm.LLVMCountBasicBlocks(value) != 0) return l.malformed("the function `{s}` is defined twice", .{name});

    var function: Function = .{ .l = l, .body = &item.body, .fn_abi = fn_abi, .value = value, .track_caller = item.track_caller };
    // The validator has checked that a function of a module with debug info has a subprogram.
    if (l.debug) |unit| function.debug = try .init(l, unit, value, item.subprogram.?, &item.body);
    // The builder is the module's: what it builds next is in another function.
    defer llvm.LLVMSetCurrentDebugLocation2(l.builder, null);
    function.lowerBody() catch |err| {
        // A refusal is only useful with its place: the same construct may be fine a block earlier.
        if (err == error.CodegenFailed) {
            l.diagnostic.message = if (function.at) |at|
                try std.fmt.allocPrint(l.arena, "`{s}`, bb{d}[{d}]: {s}", .{ name, at.block, at.statement, l.diagnostic.message })
            else
                try std.fmt.allocPrint(l.arena, "`{s}`: {s}", .{ name, l.diagnostic.message });
        }
        return err;
    };
}

/// A pointer and what it is known to be aligned to. A part of a packed value is aligned to less than its type asks,
/// so the alignment travels with the pointer and every load, store and copy states it.
pub const Address = struct {
    pointer: llvm.LLVMValueRef,
    alignment: u64,

    /// The address `bytes` further, inside the same value.
    fn offset(address: Address, l: *const Lowering, bytes: u64) Address {
        if (bytes == 0) return address;
        var index = llvm.LLVMConstInt(types.pointerSized(l), bytes, 0);
        return .{
            .pointer = llvm.LLVMBuildInBoundsGEP2(l.builder, llvm.LLVMInt8TypeInContext(l.context), address.pointer, &index, 1, ""),
            .alignment = @min(address.alignment, lowestBit(bytes)),
        };
    }
};

/// The variant a coroutine is in before it first runs (`CoroutineArgs::UNRESUMED`).
const unresumed = 0;

/// An address that is a multiple of the alignment stays one after adding a multiple of it; this is the largest power
/// of two a nonzero distance is a multiple of.
fn lowestBit(distance: u64) u64 {
    return @as(u64, 1) << @intCast(@ctz(distance));
}

/// Where a value lives: a local, a part of one, or what a pointer points at.
pub const Place = struct {
    address: Address,
    ty: schema.TypeId,
    layout: *const schema.Layout,
    /// What the wide pointer the place was reached through carries besides the address: the length of a slice or of
    /// a `str`, or of the one an unsized struct ends with. Null for a type with a size, which needs nothing more.
    extra: ?Value = null,
    /// The variant an enum is seen as, which is what its fields are the fields of. Null for a value that is not seen
    /// as a variant: the fields of a struct, a tuple or a union need none.
    variant: ?u32 = null,
};

/// What reading a place or an operand gives.
pub const Read = union(enum) {
    /// The type has no size: there is nothing to read or to write.
    nothing,
    scalar: Value,
    /// Anything else stays where it is until its bytes are copied.
    memory: Place,
};

/// An array or a slice as its layout and its type describe it together.
const Array = struct {
    element: schema.TypeId,
    layout: *const schema.Layout,
    stride: u64,
    count: Count,

    const Count = union(enum) {
        /// An array has as many elements as its type says.
        fixed: u64,
        /// A slice has as many as the pointer to it says.
        carried: Value,
    };

    fn fixed(array: Array, l: *const Lowering) codegen.Error!u64 {
        return switch (array.count) {
            .fixed => |count| count,
            .carried => l.malformed("a slice where an array belongs", .{}),
        };
    }
};

/// Whether the place is seen as a variant no value of its enum is of. rustc lays out only the variants that can exist,
/// and when at most one can, the layout is that of the one and has no room for another.
fn absent(place: Place) bool {
    const variant = place.variant orelse return false;
    return switch (place.layout.variants) {
        .single => |single| single.index != variant,
        .multiple => false,
        .empty => true,
    };
}

/// Whether values of the layout have a size only a pointer to them knows.
pub fn unsized(layout: *const schema.Layout) bool {
    return switch (layout.repr) {
        .aggregate => |aggregate| !aggregate.sized,
        else => false,
    };
}

/// What a terminator does when its callee unwinds, for a callee of this ABI. One that cannot unwind never takes the
/// path the MIR has for that: rustc decides by the ABI in the same way.
pub fn unwindOf(fn_abi: *const schema.FnAbi, unwind: schema.UnwindAction) schema.UnwindAction {
    return if (fn_abi.can_unwind) unwind else .@"unreachable";
}

/// Appends the cleanup block a callee of this ABI unwinds into, if it has one.
fn unwindsInto(
    l: *const Lowering,
    next: *std.ArrayList(schema.BlockId),
    fn_abi: *const schema.FnAbi,
    unwind: schema.UnwindAction,
) codegen.Error!void {
    switch (unwindOf(fn_abi, unwind)) {
        .cleanup => |cleanup| try next.append(l.arena, cleanup.target),
        .@"continue", .@"unreachable", .terminate => {},
    }
}

/// The ABI a call is made through. Null for the two callees that are no functions to call: an intrinsic rustc has no
/// body for, which is lowered where it stands, and an LLVM intrinsic.
pub fn calledThrough(source: *const schema.Module, call: *const @FieldType(schema.TerminatorKind, "call")) ?*const schema.FnAbi {
    switch (call.callee) {
        .intrinsic => |intrinsic| if (intrinsic.fallback == null) return null,
        else => {},
    }
    return &source.fn_abis[(call.abi orelse return null).index()];
}

/// Whether an assertion is checked at all. The ones on arithmetic are in the MIR of a function whoever compiles it,
/// and it is the crate being compiled that says whether arithmetic is checked: rustc leaves them out here in the same
/// way.
pub fn checked(source: *const schema.Module, assert: *const @FieldType(schema.TerminatorKind, "assert")) bool {
    const optional = switch (assert.msg) {
        .overflow_neg => true,
        .overflow => |overflow| switch (overflow.op) {
            .add, .sub, .mul, .shl, .shr => true,
            else => false,
        },
        else => false,
    };
    return !optional or source.overflow_checks;
}

pub const Function = struct {
    l: *const Lowering,
    body: *const schema.Body,
    fn_abi: *const schema.FnAbi,
    value: llvm.LLVMValueRef,
    /// How the result leaves the function.
    ret: abi.Passed = .ignore,
    /// By local.
    slots: []const Place = &.{},
    /// By local: whether the whole of it is assigned by one statement and nothing else can write to it.
    assigned_once: []const bool = &.{},
    /// By local: the integer constant such a statement gave it, once it is lowered. Reads take it from here, not from
    /// memory: an operand LLVM wants as an immediate has to be a constant without any optimization too, and `core`
    /// computes those from const generics by way of locals.
    constants: []?Value = &.{},
    /// The local being assigned, while it is one of `assigned_once`.
    assigning: ?usize = null,
    /// By MIR block.
    blocks: []const llvm.LLVMBasicBlockRef = &.{},
    /// By MIR block: the landing pad in front of it, once a callee unwinds into the block.
    cleanup_pads: []?llvm.LLVMBasicBlockRef = &.{},
    /// The landing pads that end the program, each with the panic function it calls.
    terminate_pads: std.ArrayList(TerminatePad) = .empty,
    /// Where a landing pad leaves what it caught, for the `resume` that passes it on.
    caught: ?Address = null,
    /// The jump that ends the entry block, once it is there.
    entry_end: ?llvm.LLVMValueRef = null,
    /// Whether every caller passes where it calls from, after the arguments the body names.
    track_caller: bool,
    /// What the caller passed for that, in a function that asks for it.
    caller_location: ?llvm.LLVMValueRef = null,
    /// The statement being lowered, as rustc counts them: the terminator comes after the last statement.
    at: ?struct { block: usize, statement: usize } = null,
    /// Where the code is in the source, in a module with debug info.
    debug: ?debuginfo.Body = null,

    fn lowerBody(f: *Function) codegen.Error!void {
        const l = f.l;
        const body = f.body;
        const args = body.locals[1..][0..body.arg_count];
        // A `rust-call` function names its last argument as one tuple, and its callers pass the fields of that.
        const taken_apart: []const schema.TypeId = if (body.spread_arg) |last| fields: {
            if (args.len == 0 or last.index() != args.len) {
                return l.malformed("the argument a caller passes field by field is not the last one", .{});
            }
            const ty = l.typeOf(args[args.len - 1].ty);
            break :fields switch (ty.kind) {
                .tuple => |tuple| tuple.fields,
                else => return l.malformed("`{f}` is passed field by field and is not a tuple", .{l.typeLabel(args[args.len - 1].ty)}),
            };
        } else &.{};
        // The arguments that are passed as the body names them.
        const whole = args.len - @intFromBool(body.spread_arg != null);
        if (f.fn_abi.args.len != whole + taken_apart.len + @intFromBool(f.track_caller)) {
            return l.unsupported("a function whose ABI has arguments the body does not name", .{});
        }

        // LLVM's entry block cannot be jumped to, and MIR's first block can.
        const start = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "start");
        llvm.LLVMPositionBuilderAtEnd(l.builder, start);

        const slots = try l.arena.alloc(Place, body.locals.len);
        var param: c_uint = 0;
        // Local 0 is the return place. A result returned in memory is written straight into the caller's.
        // The variadic arguments of a definition arrive in a `VaList`, which needs `va_start` and its kin.
        if (f.fn_abi.c_variadic) return l.unsupported("defining a C-variadic function", .{});
        f.ret = try abi.classify(l, &f.fn_abi.ret);
        slots[0] = switch (f.ret) {
            .indirect => in_memory: {
                const layout = try f.passedLayout(&f.fn_abi.ret, body.locals[0].ty);
                defer param += 1;
                break :in_memory .{
                    .address = .{ .pointer = llvm.LLVMGetParam(f.value, param), .alignment = layout.@"align" },
                    .ty = body.locals[0].ty,
                    .layout = layout,
                };
            },
            else => try f.local(body.locals[0].ty),
        };
        for (f.fn_abi.args[0..whole], args[0..whole], slots[1..][0..whole]) |*arg, declared, *slot| {
            slot.* = try f.argument(arg, declared.ty, &param);
        }
        if (body.spread_arg != null) {
            const tuple = try f.local(args[whole].ty);
            for (f.fn_abi.args[whole..][0..taken_apart.len], taken_apart, 0..) |*arg, field, index| {
                const passed = try f.argument(arg, field, &param);
                try f.write(try f.fieldOf(tuple, @intCast(index), field), try f.readPlace(passed));
            }
            slots[1 + whole] = tuple;
        }
        if (f.track_caller) {
            try f.passedAsPointer(&f.fn_abi.args[whole + taken_apart.len]);
            f.caller_location = f.takeParam(&param);
        }
        for (body.locals[1 + args.len ..], slots[1 + args.len ..]) |declared, *slot| slot.* = try f.local(declared.ty);
        f.slots = slots;
        f.assigned_once = try assignedOnce(l.arena, body);
        f.constants = try l.arena.alloc(?Value, body.locals.len);
        @memset(f.constants, null);

        const blocks = try l.arena.alloc(llvm.LLVMBasicBlockRef, body.blocks.len);
        for (blocks, 0..) |*block, index| {
            block.* = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, try l.arena.printSentinel("bb{d}", .{index}, 0));
        }
        f.blocks = blocks;
        const cleanup_pads = try l.arena.alloc(?llvm.LLVMBasicBlockRef, body.blocks.len);
        @memset(cleanup_pads, null);
        f.cleanup_pads = cleanup_pads;
        f.entry_end = llvm.LLVMBuildBr(l.builder, blocks[0]);

        const live = try f.reachable();
        for (body.blocks, blocks, live, 0..) |*block, llvm_block, is_live, index| {
            llvm.LLVMPositionBuilderAtEnd(l.builder, llvm_block);
            // A block no jump leads to cannot run, whatever it holds: it is the path of a callee that unwinds where
            // no callee can, or the side of a check rustc has decided the other way.
            if (!is_live) {
                // Nor is it the code of the line the block before it ended on.
                llvm.LLVMSetCurrentDebugLocation2(l.builder, null);
                _ = llvm.LLVMBuildUnreachable(l.builder);
                continue;
            }
            for (block.statements, 0..) |*statement, statement_index| {
                f.at = .{ .block = index, .statement = statement_index };
                f.locate(statement.span, statement.scope);
                try f.lowerStatement(statement);
            }
            f.at = .{ .block = index, .statement = block.statements.len };
            f.locate(block.terminator.span, block.terminator.scope);
            try f.lowerTerminator(&block.terminator);
        }
    }

    /// Says where in the source the code built from here on comes from. The arguments and the stack memory of a
    /// function are taken before the first call of this, and come from no line.
    fn locate(f: *Function, span: schema.SpanId, scope: ?schema.ScopeId) void {
        const debug = f.debug orelse return;
        // The validator has checked that a statement or a terminator has a scope where the module has debug info.
        llvm.LLVMSetCurrentDebugLocation2(f.l.builder, debug.location(f.l, span, scope.?));
    }

    /// The blocks a run of the function can get to, by the jumps that are built for it. The path a terminator names
    /// for a callee that unwinds is one of them only when the callee can.
    fn reachable(f: *Function) codegen.Error![]const bool {
        const l = f.l;
        const blocks = f.body.blocks;
        const live = try l.arena.alloc(bool, blocks.len);
        @memset(live, false);
        var pending: std.ArrayList(usize) = .empty;
        // The validator has checked that a body has a block.
        live[0] = true;
        try pending.append(l.arena, 0);
        while (pending.pop()) |index| {
            var next: std.ArrayList(schema.BlockId) = .empty;
            switch (blocks[index].terminator.kind) {
                .goto => |goto| try next.append(l.arena, goto.target),
                .switch_int => |*switch_int| if (decided(l.source, &blocks[index])) |only| {
                    try next.append(l.arena, only);
                } else {
                    for (switch_int.branches) |branch| try next.append(l.arena, branch.target);
                    try next.append(l.arena, switch_int.otherwise);
                },
                .drop => |*drop| {
                    try next.append(l.arena, drop.target);
                    const glue: ?*const schema.FnAbi = switch (drop.glue) {
                        .none => null,
                        .direct => |direct| try l.abiOf(direct.symbol),
                        .virtual => |virtual| &l.source.fn_abis[virtual.abi.index()],
                    };
                    if (glue) |fn_abi| try unwindsInto(l, &next, fn_abi, drop.unwind);
                },
                .call => |*call| {
                    if (call.target) |target| try next.append(l.arena, target);
                    if (calledThrough(l.source, call)) |fn_abi| try unwindsInto(l, &next, fn_abi, call.unwind);
                },
                .assert => |*assert| {
                    try next.append(l.arena, assert.target);
                    if (checked(l.source, assert)) try unwindsInto(l, &next, try l.abiOf(assert.panic), assert.unwind);
                },
                .inline_asm => |inline_asm| if (inline_asm.destination) |target| try next.append(l.arena, target),
                .@"resume", .abort, .@"return", .@"unreachable" => {},
            }
            for (next.items) |target| {
                if (live[target.index()]) continue;
                live[target.index()] = true;
                try pending.append(l.arena, target.index());
            }
        }
        return live;
    }

    /// Checks that a caller's location is passed the one way it is taken and given here: as a pointer.
    fn passedAsPointer(f: *Function, arg: *const schema.ArgAbi) codegen.Error!void {
        switch (try abi.classify(f.l, arg)) {
            .direct => |kind| if (kind.primitive == .pointer) return,
            else => {},
        }
        return f.l.malformed("the location of a caller is not passed as a pointer", .{});
    }

    /// Checks that the receiver of a method called through a vtable is passed as its address alone.
    fn passedAsThinPointer(f: *Function, arg: *const schema.ArgAbi, data: Value) codegen.Error!void {
        if (data.kind.primitive != .pointer) return f.l.malformed("a receiver whose address is not a pointer", .{});
        return f.passedAsPointer(arg);
    }

    /// The memory of a local the function owns.
    fn local(f: *Function, ty: schema.TypeId) codegen.Error!Place {
        const layout = try f.sized(ty, "a local");
        return .{ .address = f.alloca(try types.memory(f.l, layout), layout.@"align"), .ty = ty, .layout = layout };
    }

    /// The memory of an argument, with the value the caller passed in it. `param` counts the LLVM parameters taken.
    fn argument(f: *Function, arg: *const schema.ArgAbi, ty: schema.TypeId, param: *c_uint) codegen.Error!Place {
        const l = f.l;
        const layout = try f.passedLayout(arg, ty);
        switch (try abi.classify(l, arg)) {
            .ignore => return f.local(ty),
            .direct => |kind| {
                const slot = try f.local(ty);
                try f.write(slot, .{ .scalar = .{ .value = f.takeParam(param), .kind = kind } });
                return slot;
            },
            .pair => |pair| {
                const slot = try f.local(ty);
                const a = f.takeParam(param);
                const b = f.takeParam(param);
                try f.storePair(slot.address, pair, .{ .value = a, .kind = pair.a }, .{ .value = b, .kind = pair.b });
                return slot;
            },
            .cast => |cast| {
                const slot = try f.local(ty);
                f.fromCast(f.takeParam(param), cast, slot);
                return slot;
            },
            .indirect => |indirect| {
                const passed: Address = .{ .pointer = f.takeParam(param), .alignment = indirect.alignment };
                // The caller made this memory for the call, so it is the argument's own, unless the ABI aligns it
                // to less than the type asks.
                if (passed.alignment >= layout.@"align") return .{ .address = passed, .ty = ty, .layout = layout };
                const slot = try f.local(ty);
                f.copyBytes(slot.address, passed, layout.size);
                return slot;
            },
        }
    }

    fn takeParam(f: *Function, param: *c_uint) llvm.LLVMValueRef {
        defer param.* += 1;
        return llvm.LLVMGetParam(f.value, param.*);
    }

    /// The layout of a local a value is passed in or out through, which the ABI has to describe as the body does.
    fn passedLayout(f: *Function, arg: *const schema.ArgAbi, ty: schema.TypeId) codegen.Error!*const schema.Layout {
        const l = f.l;
        const layout = try f.sized(ty, "a local");
        if (l.layoutOf(arg.layout).size != layout.size) {
            return l.malformed("`{f}` is passed as a value of another size", .{l.typeLabel(ty)});
        }
        return layout;
    }

    /// The layout of a type whose values have a size of their own, which is every type a value is read or written as.
    pub fn sized(f: *Function, id: schema.TypeId, comptime what: []const u8) codegen.Error!*const schema.Layout {
        const layout = try f.laidOut(id, what);
        if (unsized(layout)) return f.l.unsupported(what ++ " of the unsized type `{f}`", .{f.l.typeLabel(id)});
        return layout;
    }

    pub fn laidOut(f: *Function, id: schema.TypeId, comptime what: []const u8) codegen.Error!*const schema.Layout {
        const l = f.l;
        const ty = l.typeOf(id);
        return l.layoutOf(ty.layout orelse return l.unsupported(what ++ " of `{f}`, a type without a layout", .{l.typeLabel(id)}));
    }

    /// Stack memory that lives as long as the call. It is taken in the entry block whichever block needs it: an
    /// `alloca` anywhere else takes new memory every time a loop comes by.
    fn alloca(f: *Function, ty: llvm.LLVMTypeRef, alignment: u64) Address {
        const l = f.l;
        const current = llvm.LLVMGetInsertBlock(l.builder);
        const located = llvm.LLVMGetCurrentDebugLocation2(l.builder);
        if (f.entry_end) |end| llvm.LLVMPositionBuilderBefore(l.builder, end);
        // Everything else is built at the end of a block, so that is where the builder goes back to. A builder set
        // in front of an instruction also takes the place in the source from it, and the entry block has none.
        defer if (f.entry_end != null) {
            llvm.LLVMPositionBuilderAtEnd(l.builder, current);
            llvm.LLVMSetCurrentDebugLocation2(l.builder, located);
        };

        const pointer = llvm.LLVMBuildAlloca(l.builder, ty, "");
        // The validator has bounded the alignment.
        llvm.LLVMSetAlignment(pointer, @intCast(alignment));
        return .{ .pointer = pointer, .alignment = alignment };
    }

    fn lowerStatement(f: *Function, statement: *const schema.Statement) codegen.Error!void {
        const l = f.l;
        switch (statement.kind) {
            .assign => |*assign| try f.lowerAssign(&assign.place, &assign.rvalue),
            // The slots live as long as the function. Telling LLVM when one is dead only lets it share stack space.
            .storage_live, .storage_dead => {},
            .assume => |*operand| _ = l.callIntrinsic("llvm.assume", &.{}, &.{(try f.scalarOf(operand, .bool)).value}),
            .copy_nonoverlapping => |*copy| {
                const from = try f.typed(&copy.src);
                const src = try f.scalarIn(from.read, .pointer);
                const dst = try f.scalarOf(&copy.dst, .pointer);
                const count = try f.scalarOf(&copy.count, .int);
                const element = try f.sized(try f.pointeeOf(from.ty), "a copy of values");
                // MIR promises that the bytes exist, so their number fits.
                const size = llvm.LLVMBuildNUWMul(l.builder, count.value, llvm.LLVMConstInt(llvm.LLVMTypeOf(count.value), element.size, 0), "");
                const alignment: c_uint = @intCast(element.@"align");
                _ = llvm.LLVMBuildMemCpy(l.builder, dst.value, alignment, src.value, alignment, size);
            },
            .set_discriminant => |*set| try f.setDiscriminant(try f.variantOf(try f.placeOf(&set.place), set.variant)),
        }
    }

    fn lowerAssign(f: *Function, place: *const schema.Place, assigned: *const schema.Rvalue) codegen.Error!void {
        const l = f.l;
        const into = try f.placeOf(place);
        const index = place.local.index();
        f.assigning = if (place.projection.len == 0 and f.assigned_once[index]) index else null;
        defer f.assigning = null;
        const value: Value = switch (assigned.*) {
            .use => |*operand| return f.write(into, try f.read(operand)),
            .copy_for_deref => |*source| return f.write(into, try f.readPlace(try f.placeOf(source))),
            // A copy of the bits, as in rustc. A shared reborrow has a type of its own, laid out the same.
            .reborrow => |*reborrow| return f.lowerTransmute(into, try f.readPlace(try f.placeOf(&reborrow.place))),
            .aggregate => |*aggregate| return f.lowerAggregate(into, aggregate),
            .repeat => |*repeat| return f.lowerRepeat(into, &repeat.operand, repeat.count),
            .ref => |*ref| return f.pointerTo(into, &ref.place),
            .address_of => |*raw| return f.pointerTo(into, &raw.place),
            .binary_op => |*op| switch (op.op) {
                .offset => moved: {
                    const pointer = try f.typed(&op.left);
                    const target = try f.sized(try f.pointeeOf(pointer.ty), "a pointer offset between values");
                    break :moved try rvalue.offset(l, try f.scalarIn(pointer.read, .pointer), try f.scalarOf(&op.right, .int), target.size);
                },
                .cmp => try rvalue.cmp(l, try f.scalarOf(&op.left, .int), try f.scalarOf(&op.right, .int), try f.scalarAt(into, "an ordering")),
                else => operated: {
                    const left = try f.read(&op.left);
                    // Wide pointers, which compare part by part.
                    if (left == .memory) break :operated try f.compareWide(op.op, left.memory, try f.read(&op.right), into);
                    break :operated try rvalue.binary(l, op.op, try f.scalarIn(left, null), try f.scalarOf(&op.right, null));
                },
            },
            .checked_binary_op => |*op| {
                const result = try rvalue.checked(l, op.op, try f.scalarOf(&op.left, .int), try f.scalarOf(&op.right, .int));
                // The result is the tuple `(T, bool)`, which rustc lays out as a pair of scalars.
                const pair = switch (into.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return l.malformed("a checked operator assigns to a place that is not a pair of scalars", .{}),
                };
                return f.storePair(into.address, pair, result.value, result.overflowed);
            },
            .unary_op => |*op| switch (op.op) {
                .ptr_metadata => return f.lowerMetadata(into, &op.operand),
                else => try rvalue.unary(l, op.op, try f.scalarOf(&op.operand, null)),
            },
            .cast => |*cast| return f.lowerCast(into, cast),
            .discriminant => |*source| try f.discriminantOf(try f.placeOf(source), try f.scalarAt(into, "a discriminant")),
            .thread_local_ref => |ref| try f.asPointer(try globals.threadLocal(l, ref.symbol), try f.scalarAt(into, "the address of a static")),
            else => |*other| return l.unsupported("the rvalue `{s}`", .{@tagName(other.*)}),
        };
        try f.write(into, .{ .scalar = value });
    }

    /// Compares two wide pointers as rustc's backends do: by the address first, then by what the pointers carry,
    /// both unsigned.
    fn compareWide(f: *Function, op: schema.BinOp, left: Place, right: Read, into: Place) codegen.Error!Value {
        const l = f.l;
        const b = l.builder;
        const pair = switch (left.layout.repr) {
            .scalar_pair => |pair| pair,
            else => return l.unsupported("the operator `{s}` on values that are not scalars", .{@tagName(op)}),
        };
        const other = switch (right) {
            .memory => |place| place,
            else => return l.malformed("the operator `{s}` on a wide pointer and a scalar", .{@tagName(op)}),
        };
        const kind = try f.scalarAt(into, "a comparison");
        const a0, const a1 = try f.loadPair(left.address, pair);
        const b0, const b1 = try f.loadPair(other.address, pair);
        const value = switch (op) {
            .eq => llvm.LLVMBuildAnd(b, llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, a0.value, b0.value, ""), llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, a1.value, b1.value, ""), ""),
            .ne => llvm.LLVMBuildOr(b, llvm.LLVMBuildICmp(b, llvm.LLVMIntNE, a0.value, b0.value, ""), llvm.LLVMBuildICmp(b, llvm.LLVMIntNE, a1.value, b1.value, ""), ""),
            .lt, .le, .gt, .ge => ordered: {
                const strict: llvm.LLVMIntPredicate = switch (op) {
                    .lt, .le => llvm.LLVMIntULT,
                    else => llvm.LLVMIntUGT,
                };
                const second: llvm.LLVMIntPredicate = switch (op) {
                    .lt => llvm.LLVMIntULT,
                    .le => llvm.LLVMIntULE,
                    .gt => llvm.LLVMIntUGT,
                    else => llvm.LLVMIntUGE,
                };
                const first_decides = llvm.LLVMBuildICmp(b, strict, a0.value, b0.value, "");
                const first_equal = llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, a0.value, b0.value, "");
                const then_second = llvm.LLVMBuildAnd(b, first_equal, llvm.LLVMBuildICmp(b, second, a1.value, b1.value, ""), "");
                break :ordered llvm.LLVMBuildOr(b, first_decides, then_second, "");
            },
            else => return l.unsupported("the operator `{s}` on values that are not scalars", .{@tagName(op)}),
        };
        return .{ .value = value, .kind = kind };
    }

    /// The scalar a place holds, for a result that can only be one.
    fn scalarAt(f: *Function, into: Place, comptime what: []const u8) codegen.Error!schema.Scalar {
        return switch (into.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => f.l.malformed(what ++ " is assigned to a place that holds no scalar", .{}),
        };
    }

    /// The discriminant of the enum in a place.
    fn discriminantOf(f: *Function, of: Place, to: schema.Scalar) codegen.Error!Value {
        const l = f.l;
        const ty = l.typeOf(of.ty);
        switch (of.layout.variants) {
            // Only one variant can exist, so nothing is stored to tell it by.
            .single => |single| {
                const discr: u128 = switch (ty.kind) {
                    .adt => |adt| if (single.index < adt.variants.len) adt.variants[single.index].discr else {
                        return l.malformed("`{f}` has no variant {d}", .{ l.typeLabel(of.ty), single.index });
                    },
                    // rustc defines the discriminant of a type that is no enum as the index of its only variant.
                    else => single.index,
                };
                if (to.primitive != .int) return l.malformed("a discriminant that is not an integer", .{});
                return .{ .value = types.integer(try types.scalar(l, to, .immediate), discr), .kind = to };
            },
            .multiple => |multiple| {
                const tag = try f.loadScalar(try f.tagOf(of, multiple.tag_field, multiple.tag), multiple.tag);
                return enums.discriminant(l, multiple.tag_encoding, tag, to);
            },
            // No value of the type exists, so the code that reads one is never run: rustc's LLVM backend gives
            // poison here as well.
            .empty => {
                if (to.primitive != .int) return l.malformed("a discriminant that is not an integer", .{});
                return .{ .value = llvm.LLVMGetPoison(try types.scalar(l, to, .immediate)), .kind = to };
            },
        }
    }

    /// Makes the enum in a place the variant the place is seen as. The fields of the variant are written apart
    /// from this.
    fn setDiscriminant(f: *Function, place: Place) codegen.Error!void {
        const l = f.l;
        const ty = l.typeOf(place.ty);
        // `variantOf` has checked both.
        const variant = place.variant.?;
        const discr: u128 = switch (ty.kind) {
            .adt => |adt| adt.variants[variant].discr,
            // rustc numbers the states of a coroutine by their variants.
            else => variant,
        };
        // No value is of such a variant, so the program is wrong to get here. rustc has it stop.
        if (absent(place)) {
            _ = l.callIntrinsic("llvm.trap", &.{}, &.{});
            return;
        }
        switch (place.layout.variants) {
            // The only variant there is has nothing to tell it from.
            .single, .empty => {},
            .multiple => |multiple| {
                const tag = try enums.tag(l, multiple.tag_encoding, multiple.tag, variant, discr) orelse return;
                try f.storeScalar(tag, try f.tagOf(place, multiple.tag_field, multiple.tag), multiple.tag);
            },
        }
    }

    /// Where an enum with several variants keeps its tag.
    fn tagOf(f: *Function, place: Place, field: u32, tag: schema.Scalar) codegen.Error!Address {
        const l = f.l;
        const offset = switch (place.layout.fields) {
            .arbitrary => |fields| if (field < fields.offsets.len) fields.offsets[field] else {
                return l.malformed("an enum whose tag is field {d} of {d}", .{ field, fields.offsets.len });
            },
            else => return l.malformed("an enum whose tag is not one of its fields", .{}),
        };
        if (offset > place.layout.size or place.layout.size - offset < types.bits(l, tag) / 8) {
            return l.malformed("a tag that does not fit into its enum", .{});
        }
        return place.address.offset(l, offset);
    }

    /// An enum seen as one of its variants: the same bytes, with the fields of that variant.
    fn variantOf(f: *Function, place: Place, variant: u32) codegen.Error!Place {
        const l = f.l;
        const ty = l.typeOf(place.ty);
        const count = switch (ty.kind) {
            .adt => |adt| if (adt.kind == .@"enum") adt.variants.len else 0,
            // The state of a coroutine is laid out in variants too: unresumed, returned, panicked, and one per
            // suspension point. Its type does not list them; its layout does.
            .coroutine => switch (place.layout.variants) {
                .multiple => |multiple| multiple.variants.len,
                .single => |single| single.index + 1,
                .empty => 0,
            },
            else => return l.unsupported("a variant of `{f}`", .{l.typeLabel(place.ty)}),
        };
        if (variant >= count) return l.malformed("`{f}` has no variant {d}", .{ l.typeLabel(place.ty), variant });
        var seen = place;
        seen.variant = variant;
        return seen;
    }

    /// Assigns a pointer or a reference to a place: its address, and with it what a wide pointer carries.
    fn pointerTo(f: *Function, into: Place, place: *const schema.Place) codegen.Error!void {
        const l = f.l;
        const target = try f.placeOf(place);
        switch (into.layout.repr) {
            .scalar => |repr| {
                if (target.extra != null) return l.malformed("a thin pointer to a value of an unsized type", .{});
                try f.write(into, .{ .scalar = try f.asPointer(target.address.pointer, repr.scalar) });
            },
            .scalar_pair => |pair| {
                const extra = target.extra orelse return l.malformed("a wide pointer to a value of a type with a size", .{});
                try f.storePair(into.address, pair, try f.asPointer(target.address.pointer, pair.a), extra);
            },
            else => return l.malformed("a pointer that is neither a scalar nor a pair of them", .{}),
        }
    }

    /// An address as a value of the kind a pointer is stored as.
    fn asPointer(f: *Function, address: llvm.LLVMValueRef, kind: schema.Scalar) codegen.Error!Value {
        if (kind.primitive != .pointer) return f.l.malformed("an address is assigned to something that is not a pointer", .{});
        return .{ .value = address, .kind = kind };
    }

    /// Assigns what a pointer carries besides its address.
    fn lowerMetadata(f: *Function, into: Place, operand: *const schema.Operand) codegen.Error!void {
        const l = f.l;
        switch (try f.read(operand)) {
            // A thin pointer carries nothing, and the place is one for nothing.
            .scalar => |pointer| {
                if (pointer.kind.primitive != .pointer) return l.malformed("the metadata of a value that is no pointer", .{});
                try f.write(into, .nothing);
            },
            .memory => |pointer| switch (pointer.layout.repr) {
                .scalar_pair => |pair| try f.write(into, .{ .scalar = try f.loadScalar(pointer.address.offset(l, pair.b_offset), pair.b) }),
                else => return l.malformed("the metadata of a value that is no pointer", .{}),
            },
            .nothing => return l.malformed("the metadata of a value without a size", .{}),
        }
    }

    /// Writes the parts of a new value where they belong in it, one after another.
    fn lowerAggregate(f: *Function, into: Place, aggregate: *const @FieldType(schema.Rvalue, "aggregate")) codegen.Error!void {
        const l = f.l;
        const ty = l.typeOf(aggregate.ty);
        const operands = aggregate.operands;
        switch (aggregate.kind) {
            .array => {
                const array = try f.arrayOf(into);
                const count = try array.fixed(l);
                if (operands.len != count) return l.malformed("an array of {d} is built from {d} values", .{ count, operands.len });
                for (operands, 0..) |*operand, index| try f.write(nth(l, into, array, index), try f.read(operand));
            },
            .tuple => {
                const fields = switch (ty.kind) {
                    .tuple => |tuple| tuple.fields,
                    else => return l.malformed("`{f}` is built as a tuple", .{l.typeLabel(aggregate.ty)}),
                };
                if (operands.len != fields.len) return l.malformed("`{f}` is built from {d} values", .{ l.typeLabel(aggregate.ty), operands.len });
                for (operands, fields, 0..) |*operand, field, index| {
                    try f.write(try f.fieldOf(into, @intCast(index), field), try f.read(operand));
                }
            },
            .adt => |adt| {
                const declared = switch (ty.kind) {
                    .adt => |declared| declared,
                    else => return l.malformed("`{f}` is built as a struct", .{l.typeLabel(aggregate.ty)}),
                };
                if (adt.variant >= declared.variants.len) return l.malformed("`{f}` has no variant {d}", .{ l.typeLabel(aggregate.ty), adt.variant });
                const fields = declared.variants[adt.variant].fields;
                const is_enum = declared.kind == .@"enum";
                const target = if (is_enum) try f.variantOf(into, adt.variant) else into;
                if (adt.active_field) |active| {
                    // A union is built from the one field that is written.
                    if (operands.len != 1 or active >= fields.len) return l.malformed("`{f}` is built from a field it does not have", .{l.typeLabel(aggregate.ty)});
                    return f.write(try f.fieldOf(target, active, fields[active].ty), try f.read(&operands[0]));
                }
                if (operands.len != fields.len) return l.malformed("`{f}` is built from {d} values", .{ l.typeLabel(aggregate.ty), operands.len });
                for (operands, fields, 0..) |*operand, field, index| {
                    try f.write(try f.fieldOf(target, @intCast(index), field.ty), try f.read(operand));
                }
                // After the fields, as rustc does it: in a niche the tag is the field of another variant, and where
                // the two share bytes the tag has to be what stays.
                if (is_enum) try f.setDiscriminant(target);
            },
            // A pointer put together from its address and what it carries.
            .raw_ptr => {
                if (operands.len != 2) return l.malformed("a pointer is built from {d} values", .{operands.len});
                const address = try f.scalarOf(&operands[0], .pointer);
                const carried = try f.read(&operands[1]);
                switch (into.layout.repr) {
                    .scalar => |repr| {
                        if (carried != .nothing) return l.malformed("a thin pointer is built with metadata", .{});
                        try f.write(into, .{ .scalar = try f.asPointer(address.value, repr.scalar) });
                    },
                    .scalar_pair => |pair| try f.storePair(into.address, pair, try f.asPointer(address.value, pair.a), try f.scalarIn(carried, null)),
                    else => return l.malformed("a pointer that is neither a scalar nor a pair of them", .{}),
                }
            },
            // A closure is laid out as a struct of what it captures, and its type does not list that.
            .closure => {
                const captures = switch (into.layout.fields) {
                    .arbitrary => |fields| fields.offsets.len,
                    else => return l.malformed("the closure `{f}` is not laid out as a struct", .{l.typeLabel(aggregate.ty)}),
                };
                if (operands.len != captures) return l.malformed("`{f}` is built from {d} values", .{ l.typeLabel(aggregate.ty), operands.len });
                for (operands, 0..) |*operand, index| {
                    const captured = try f.typed(operand);
                    const field = captured.ty orelse return l.malformed("a closure captures the answer to a runtime check", .{});
                    try f.write(try f.fieldOf(into, @intCast(index), field), captured.read);
                }
            },
            // A coroutine is built in its first state, unresumed, from what it captures: those are the fields of
            // the coroutine as a whole, which every state shares (`codegen_rvalue` in rustc's backends).
            .coroutine => {
                for (operands, 0..) |*operand, index| {
                    const captured = try f.typed(operand);
                    const field = captured.ty orelse return l.malformed("a coroutine captures the answer to a runtime check", .{});
                    try f.write(try f.fieldOf(into, @intCast(index), field), captured.read);
                }
                try f.setDiscriminant(try f.variantOf(into, unresumed));
            },
            else => |other| return l.unsupported("a value built as `{s}`", .{@tagName(other)}),
        }
    }

    /// Writes one value into every element of an array.
    fn lowerRepeat(f: *Function, into: Place, operand: *const schema.Operand, count: u64) codegen.Error!void {
        const l = f.l;
        const b = l.builder;
        const array = try f.arrayOf(into);
        const declared = try array.fixed(l);
        if (declared != count) return l.malformed("an array of {d} is filled with {d} values", .{ declared, count });
        const value = try f.read(operand);
        if (count == 0 or array.layout.size == 0) return;

        const index_ty = types.pointerSized(l);
        const before = llvm.LLVMGetInsertBlock(b);
        const loop = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "repeat");
        const after = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "repeated");
        _ = llvm.LLVMBuildBr(b, loop);

        llvm.LLVMPositionBuilderAtEnd(b, loop);
        const index = llvm.LLVMBuildPhi(b, index_ty, "");
        try f.write(elementAt(l, into, array, index), value);
        const next = llvm.LLVMBuildNUWAdd(b, index, llvm.LLVMConstInt(index_ty, 1, 0), "");
        var incoming = [_]llvm.LLVMValueRef{ llvm.LLVMConstInt(index_ty, 0, 0), next };
        var from = [_]llvm.LLVMBasicBlockRef{ before, loop };
        llvm.LLVMAddIncoming(index, &incoming, &from, incoming.len);
        const done = llvm.LLVMBuildICmp(b, llvm.LLVMIntEQ, next, llvm.LLVMConstInt(index_ty, count, 0), "");
        _ = llvm.LLVMBuildCondBr(b, done, after, loop);

        llvm.LLVMPositionBuilderAtEnd(b, after);
    }

    fn lowerCast(f: *Function, into: Place, cast: *const @FieldType(schema.Rvalue, "cast")) codegen.Error!void {
        const l = f.l;
        const operand = try f.read(&cast.operand);
        const scalar: ?schema.Scalar = switch (into.layout.repr) {
            .scalar => |repr| repr.scalar,
            else => null,
        };
        switch (cast.kind) {
            // The operand is the function item itself, or a closure that captures nothing: a value without a size.
            // The pointer comes from the symbol rustc has named for it.
            inline .reify_fn_pointer, .closure_fn_pointer => |reified| {
                const kind = scalar orelse return l.malformed("a function pointer that is not a scalar", .{});
                return f.write(into, .{ .scalar = try f.asPointer(try l.functionOf(reified.symbol), kind) });
            },
            .unsize => |unsize| return f.lowerUnsize(into, operand, unsize.metadata),
            // What a `Box` holds is the pointer it is read as: the same bytes.
            .transmute, .box_deref_transmute => return f.lowerTransmute(into, operand),
            // A pointer that changes only its Rust type stays the same value, a wide one too; one that gives up what
            // it carries keeps its address.
            .ptr_to_ptr, .mut_to_const_pointer => if (operand == .memory) {
                const from = operand.memory;
                const pair = switch (from.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return l.malformed("a pointer cast of a value that is no pointer", .{}),
                };
                if (scalar) |thin| {
                    return f.write(into, .{ .scalar = try rvalue.cast(l, cast.kind, try f.loadScalar(from.address, pair.a), thin) });
                }
                if (into.layout.repr != .scalar_pair) return l.malformed("a pointer cast to a value that is no pointer", .{});
                return f.write(into, operand);
            },
            else => {},
        }
        const to = scalar orelse {
            return l.unsupported("the cast `{s}` to `{f}`, which is not a scalar", .{ @tagName(cast.kind), l.typeLabel(cast.ty) });
        };
        try f.write(into, .{ .scalar = try rvalue.cast(l, cast.kind, try f.scalarIn(operand, null), to) });
    }

    /// Makes a wide pointer of a pointer: what rustc has found the new one to carry becomes a part of it.
    fn lowerUnsize(f: *Function, into: Place, operand: Read, metadata: schema.UnsizeMetadata) codegen.Error!void {
        const l = f.l;
        const pair = switch (into.layout.repr) {
            .scalar_pair => |pair| pair,
            // A struct that holds the pointer among fields of its own, which would have to be copied around it.
            else => return l.unsupported("an unsizing cast to `{f}`, which is not a pair of scalars", .{l.typeLabel(into.ty)}),
        };
        const address: Value, const carried: ?Value = switch (operand) {
            .scalar => |thin| .{ thin, null },
            .memory => |wide| switch (wide.layout.repr) {
                .scalar_pair => |from| both: {
                    const a, const b = try f.loadPair(wide.address, from);
                    break :both .{ a, b };
                },
                else => return l.unsupported("an unsizing cast of a value that is not a pair of scalars", .{}),
            },
            .nothing => return l.malformed("an unsizing cast of a value without a size", .{}),
        };
        if (address.kind.primitive != .pointer) return l.malformed("an unsizing cast of a value that is no pointer", .{});
        if ((carried != null) != (metadata == .upcast)) {
            return l.malformed("an unsizing cast to `{s}` of a pointer that carries what it should not", .{@tagName(metadata)});
        }

        const expected: std.meta.Tag(schema.Primitive) = if (metadata == .length) .int else .pointer;
        if (pair.b.primitive != expected) return l.malformed("a wide pointer that carries a `{s}` for its `{s}`", .{ @tagName(pair.b.primitive), @tagName(metadata) });
        const extra: llvm.LLVMValueRef = switch (metadata) {
            .length => |length| llvm.LLVMConstInt(try types.scalar(l, pair.b, .immediate), length.count, 0),
            .vtable => |vtable| try globals.address(l, vtable.alloc, 0),
            // A vtable starts as the vtable of the first supertrait does, and so on up, so those need no other; for
            // any other supertrait it keeps a pointer to a vtable of that one in an entry of its own.
            .upcast => |upcast| if (upcast.slot) |slot| try f.vtableEntry(carried.?, slot) else carried.?.value,
        };
        try f.storePair(into.address, pair, try f.asPointer(address.value, pair.a), .{ .value = extra, .kind = pair.b });
    }

    /// The pointer a vtable holds in one of its entries: the drop glue, a method or the vtable of a supertrait.
    fn vtableEntry(f: *Function, vtable: Value, index: u64) codegen.Error!llvm.LLVMValueRef {
        return f.vtableSlot(vtable, index, llvm.LLVMPointerTypeInContext(f.l.context, 0));
    }

    /// The number a vtable holds in one of its entries: the size or the alignment of the type behind it.
    pub fn vtableWord(f: *Function, vtable: Value, index: u64) codegen.Error!llvm.LLVMValueRef {
        return f.vtableSlot(vtable, index, types.pointerSized(f.l));
    }

    /// What a vtable holds in one of its entries, each as large as a pointer.
    fn vtableSlot(f: *Function, vtable: Value, index: u64, ty: llvm.LLVMTypeRef) codegen.Error!llvm.LLVMValueRef {
        const l = f.l;
        if (vtable.kind.primitive != .pointer) return l.malformed("a vtable that is not a pointer", .{});
        const first: Address = .{ .pointer = vtable.value, .alignment = types.abiAlignment(l, ty) };
        const entry = first.offset(l, index * (l.source.target.pointer_width / 8));
        const loaded = llvm.LLVMBuildLoad2(l.builder, ty, entry.pointer, "");
        llvm.LLVMSetAlignment(loaded, @intCast(entry.alignment));
        return loaded;
    }

    /// Assigns the bytes of a value as a value of another type of the same size.
    fn lowerTransmute(f: *Function, into: Place, value: Read) codegen.Error!void {
        const l = f.l;
        switch (value) {
            .nothing => try f.write(into, .nothing),
            .scalar => |scalar| switch (into.layout.repr) {
                .scalar => |repr| try f.write(into, .{ .scalar = try rvalue.cast(l, .transmute, scalar, repr.scalar) }),
                // Stored as what it is: the place holds the same bytes whatever they are read as later.
                else => {
                    if (types.bits(l, scalar.kind) != into.layout.size * 8) return l.malformed("a transmute between values of different sizes", .{});
                    try f.storeScalar(scalar, into.address, scalar.kind);
                },
            },
            .memory => |from| {
                if (from.layout.size != into.layout.size) return l.malformed("a transmute between values of different sizes", .{});
                switch (into.layout.repr) {
                    .scalar => |repr| try f.write(into, .{ .scalar = try f.loadScalar(from.address, repr.scalar) }),
                    else => f.copyBytes(into.address, from.address, into.layout.size),
                }
            },
        }
    }

    fn lowerTerminator(f: *Function, terminator: *const schema.Terminator) codegen.Error!void {
        const l = f.l;
        switch (terminator.kind) {
            .goto => |goto| _ = llvm.LLVMBuildBr(l.builder, f.blocks[goto.target.index()]),
            .switch_int => |*switch_int| {
                if (decided(l.source, &f.body.blocks[f.at.?.block])) |only| {
                    _ = llvm.LLVMBuildBr(l.builder, f.blocks[only.index()]);
                    return;
                }
                const discr = try f.scalarOf(&switch_int.discr, null);
                switch (discr.kind.primitive) {
                    .bool, .int => {},
                    else => return l.malformed("a switch on a value that is neither an integer nor a boolean", .{}),
                }
                const ty = llvm.LLVMTypeOf(discr.value);
                const branches = switch_int.branches;
                const built = llvm.LLVMBuildSwitch(l.builder, discr.value, f.blocks[switch_int.otherwise.index()], @intCast(branches.len));
                for (branches) |branch| {
                    llvm.LLVMAddCase(built, types.integer(ty, branch.value), f.blocks[branch.target.index()]);
                }
            },
            .@"return" => try f.lowerReturn(),
            .@"unreachable" => _ = llvm.LLVMBuildUnreachable(l.builder),
            .assert => |*assert| try f.lowerAssert(assert),
            .drop => |*drop| try f.lowerDrop(drop),
            .call => |*call| try f.lowerCall(call),
            // What the landing pad in front of this path caught goes on to the caller.
            .@"resume" => {
                const slot = f.caughtSlot();
                const caught = llvm.LLVMBuildLoad2(l.builder, l.caughtType(), slot.pointer, "");
                llvm.LLVMSetAlignment(caught, @intCast(slot.alignment));
                _ = llvm.LLVMBuildResume(l.builder, caught);
            },
            .abort => |abort| {
                _ = try f.callWithScalars(try l.abiOf(abort.panic), try l.functionOf(abort.panic), &.{}, .@"unreachable");
                _ = llvm.LLVMBuildUnreachable(l.builder);
            },
            .inline_asm => |*inline_asm| try f.lowerBareAsm(inline_asm),
        }
    }

    /// Comment-only assembly preserves tied values. A non-elidable block still needs an opaque LLVM barrier.
    fn lowerBareAsm(f: *Function, inline_asm: *const @FieldType(schema.TerminatorKind, "inline_asm")) codegen.Error!void {
        const l = f.l;
        if (!inline_asm.instruction_free) return l.unsupported("the terminator `inline_asm` with instructions", .{});
        const target = inline_asm.destination orelse return l.unsupported("inline assembly that does not return", .{});
        const values = try l.arena.alloc(Read, inline_asm.operands.len);
        const escaped = try l.arena.alloc(?Address, inline_asm.operands.len);
        @memset(escaped, null);
        // Every input is read before any output is written: an output may be the place of another operand's input.
        for (inline_asm.operands, values, escaped) |*operand, *value, *escaped_slot| {
            const input = operand.in_value orelse {
                if (operand.out_place != null) return l.unsupported("an output of inline assembly without an input", .{});
                value.* = .nothing;
                continue;
            };
            value.* = switch (try f.read(&input)) {
                .memory => |from| copied: {
                    const word = llvm.LLVMInt8TypeInContext(l.context);
                    const slot = f.alloca(llvm.LLVMArrayType2(word, from.layout.size), from.layout.@"align");
                    f.copyBytes(slot, from.address, from.layout.size);
                    break :copied .{ .memory = .{ .address = slot, .ty = from.ty, .layout = from.layout } };
                },
                else => |value_read| value_read,
            };
            if (!inline_asm.can_elide) switch (value.*) {
                .scalar => |scalar| {
                    const buffer = f.alloca(llvm.LLVMTypeOf(scalar.value), 1);
                    llvm.LLVMSetAlignment(llvm.LLVMBuildStore(l.builder, scalar.value, buffer.pointer), 1);
                    escaped_slot.* = buffer;
                },
                .memory => |from| escaped_slot.* = from.address,
                .nothing => {},
            };
        }
        if (!inline_asm.can_elide) {
            // Escape the addresses of the saved operands so LLVM cannot simplify the outputs to their inputs.
            // A memory clobber is also required for asm with no operands. For a non-elidable nomem or readonly
            // block the stronger clobber is conservative. One pointer per call avoids register pressure limits.
            var barrier_emitted = false;
            for (escaped) |slot| {
                if (slot) |buffer| {
                    f.bareAsmBarrier(buffer.pointer);
                    barrier_emitted = true;
                }
            }
            if (!barrier_emitted) f.bareAsmBarrier(null);
            for (values, escaped) |*value, slot| switch (value.*) {
                .scalar => |*scalar| {
                    scalar.value = llvm.LLVMBuildLoad2(l.builder, llvm.LLVMTypeOf(scalar.value), slot.?.pointer, "");
                    llvm.LLVMSetAlignment(scalar.value, 1);
                },
                else => {},
            };
        }
        for (inline_asm.operands, values) |*operand, value| {
            const place = operand.out_place orelse continue;
            const into = try f.placeOf(&place);
            const same = switch (value) {
                .scalar => |scalar| into.layout.repr == .scalar and std.meta.eql(scalar.kind.primitive, into.layout.repr.scalar.scalar.primitive),
                .memory => |from| from.layout.size == into.layout.size and into.layout.repr != .scalar,
                .nothing => into.layout.size == 0,
            };
            if (!same) return l.unsupported("inline assembly whose output is not of its input's kind", .{});
            try f.write(into, value);
        }
        _ = llvm.LLVMBuildBr(l.builder, f.blocks[target.index()]);
    }

    fn bareAsmBarrier(f: *Function, buffer: llvm.LLVMValueRef) void {
        const l = f.l;
        var param: llvm.LLVMTypeRef = if (buffer != null) llvm.LLVMTypeOf(buffer) else null;
        const count: c_uint = @intFromBool(buffer != null);
        const fn_ty = llvm.LLVMFunctionType(llvm.LLVMVoidTypeInContext(l.context), &param, count, 0);
        const constraints: []const u8 = if (buffer != null) "r,~{memory}" else "~{memory}";
        const barrier = llvm.LLVMGetInlineAsm(fn_ty, "", 0, constraints.ptr, constraints.len, 1, 0, llvm.LLVMInlineAsmDialectATT, 0);
        var arg = buffer;
        _ = llvm.LLVMBuildCall2(l.builder, fn_ty, barrier, &arg, count, "");
    }

    /// A failed assertion is a panic: a call of the function rustc has for the message, which does not return.
    fn lowerAssert(f: *Function, assert: *const @FieldType(schema.TerminatorKind, "assert")) codegen.Error!void {
        const l = f.l;
        const target = f.blocks[assert.target.index()];
        if (!checked(l.source, assert)) {
            _ = llvm.LLVMBuildBr(l.builder, target);
            return;
        }

        const cond = try f.scalarOf(&assert.cond, .bool);
        const failed = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "panic");
        _ = if (assert.expected)
            llvm.LLVMBuildCondBr(l.builder, cond.value, target, failed)
        else
            llvm.LLVMBuildCondBr(l.builder, cond.value, failed, target);

        llvm.LLVMPositionBuilderAtEnd(l.builder, failed);
        // What the message is about comes first, for the few panic functions that print it.
        var args: std.ArrayList(llvm.LLVMValueRef) = .empty;
        switch (assert.msg) {
            .bounds_check => |*check| {
                try args.append(l.arena, (try f.scalarOf(&check.index, .int)).value);
                try args.append(l.arena, (try f.scalarOf(&check.len, .int)).value);
            },
            .misaligned_pointer_dereference => |*misaligned| {
                try args.append(l.arena, (try f.scalarOf(&misaligned.required, .int)).value);
                try args.append(l.arena, (try f.scalarOf(&misaligned.found, .int)).value);
            },
            .invalid_enum_construction => |*invalid| try args.append(l.arena, (try f.scalarOf(&invalid.operand, .int)).value),
            else => {},
        }
        try args.append(l.arena, try f.locationOf(&assert.caller_location));

        _ = try f.callWithScalars(try l.abiOf(assert.panic), try l.functionOf(assert.panic), args.items, assert.unwind);
        _ = llvm.LLVMBuildUnreachable(l.builder);
    }

    /// Runs the drop glue of the value in a place, if its type has any.
    fn lowerDrop(f: *Function, drop: *const @FieldType(schema.TerminatorKind, "drop")) codegen.Error!void {
        const l = f.l;
        const target = f.blocks[drop.target.index()];
        switch (drop.glue) {
            .none => {},
            .direct => |direct| {
                const place = try f.placeOf(&drop.place);
                // The glue takes a pointer to the value, a wide one where the type has no size of its own.
                const passed: []const llvm.LLVMValueRef = if (place.extra) |extra| &.{ place.address.pointer, extra.value } else &.{place.address.pointer};
                _ = try f.callWithScalars(try l.abiOf(direct.symbol), try l.functionOf(direct.symbol), passed, drop.unwind);
            },
            // Which type is behind a trait object is known when the program runs, and its vtable starts with the
            // glue of that type.
            .virtual => |virtual| {
                const place = try f.placeOf(&drop.place);
                const vtable = place.extra orelse return l.malformed("a value is dropped through a vtable its pointer does not carry", .{});
                const fn_abi = &l.source.fn_abis[virtual.abi.index()];
                const glue = try f.vtableEntry(vtable, 0);
                // A type with nothing to drop has no glue, and its vtable a null pointer for it.
                const dropping = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "drop");
                _ = llvm.LLVMBuildCondBr(l.builder, llvm.LLVMBuildIsNull(l.builder, glue, ""), target, dropping);
                llvm.LLVMPositionBuilderAtEnd(l.builder, dropping);
                _ = try f.callWithScalars(fn_abi, glue, &.{place.address.pointer}, drop.unwind);
            },
        }
        _ = llvm.LLVMBuildBr(l.builder, target);
    }

    /// Calls a function, as an `invoke` when something is to be done if it unwinds, and leaves the builder where the
    /// call returns to.
    fn callOrInvoke(
        f: *Function,
        fn_abi: *const schema.FnAbi,
        callee: llvm.LLVMValueRef,
        args: []const llvm.LLVMValueRef,
        unwind: schema.UnwindAction,
    ) codegen.Error!llvm.LLVMValueRef {
        const l = f.l;
        const pad = switch (unwindOf(fn_abi, unwind)) {
            // Nothing is done when the callee unwinds, so a plain call is the whole of it.
            .@"continue", .@"unreachable" => return f.rarely(try abi.call(l, fn_abi, callee, args, null)),
            .cleanup => |cleanup| try f.cleanupPad(cleanup.target),
            .terminate => |terminate| try f.terminatePad(terminate.panic),
        };
        const returned = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "");
        const result = try abi.call(l, fn_abi, callee, args, .{ .returned = returned, .pad = pad });
        llvm.LLVMPositionBuilderAtEnd(l.builder, returned);
        return f.rarely(result);
    }

    /// Marks a call made while cleaning up as one that is rarely made: cleanup only runs once something is thrown.
    fn rarely(f: *Function, site: llvm.LLVMValueRef) llvm.LLVMValueRef {
        const at = f.at orelse return site;
        if (f.body.blocks[at.block].cleanup) attributes.set(f.l, .{ .call = site }, attributes.function_index, "cold");
        return site;
    }

    /// The landing pad in front of a cleanup block: what a callee throws lands there, is kept for the `resume` at the
    /// end of the path, and the block runs.
    fn cleanupPad(f: *Function, target: schema.BlockId) codegen.Error!llvm.LLVMBasicBlockRef {
        const l = f.l;
        const known = &f.cleanup_pads[target.index()];
        if (known.*) |pad| return pad;

        const slot = f.caughtSlot();
        const current = llvm.LLVMGetInsertBlock(l.builder);
        defer llvm.LLVMPositionBuilderAtEnd(l.builder, current);
        // The pad is no code of the call it stands behind, and of no other line either.
        const located = llvm.LLVMGetCurrentDebugLocation2(l.builder);
        defer llvm.LLVMSetCurrentDebugLocation2(l.builder, located);
        llvm.LLVMSetCurrentDebugLocation2(l.builder, null);
        const pad = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "cleanup");
        llvm.LLVMPositionBuilderAtEnd(l.builder, pad);
        const caught = try l.landingPad(f.value, 0);
        llvm.LLVMSetCleanup(caught, 1);
        llvm.LLVMSetAlignment(llvm.LLVMBuildStore(l.builder, caught, slot.pointer), @intCast(slot.alignment));
        _ = llvm.LLVMBuildBr(l.builder, f.blocks[target.index()]);
        known.* = pad;
        return pad;
    }

    const TerminatePad = struct {
        panic: schema.SymbolId,
        block: llvm.LLVMBasicBlockRef,
    };

    /// The landing pad of a callee that must not unwind: whatever it throws, the program ends in the panic function
    /// rustc has for that.
    fn terminatePad(f: *Function, panic: schema.SymbolId) codegen.Error!llvm.LLVMBasicBlockRef {
        const l = f.l;
        for (f.terminate_pads.items) |known| if (known.panic == panic) return known.block;

        const current = llvm.LLVMGetInsertBlock(l.builder);
        defer llvm.LLVMPositionBuilderAtEnd(l.builder, current);
        const located = llvm.LLVMGetCurrentDebugLocation2(l.builder);
        defer llvm.LLVMSetCurrentDebugLocation2(l.builder, located);
        llvm.LLVMSetCurrentDebugLocation2(l.builder, null);
        const pad = llvm.LLVMAppendBasicBlockInContext(l.context, f.value, "terminate");
        llvm.LLVMPositionBuilderAtEnd(l.builder, pad);
        const caught = try l.landingPad(f.value, 1);
        // A filter that lets nothing through, so that the pad is entered whatever is thrown.
        llvm.LLVMAddClause(caught, llvm.LLVMConstArray2(llvm.LLVMPointerTypeInContext(l.context, 0), null, 0));
        // One pad serves every call of the function that must not unwind, so the panic is the function's as a
        // whole. It needs a place: LLVM takes no call of a function it could inline without one.
        if (f.debug) |debug| llvm.LLVMSetCurrentDebugLocation2(l.builder, debug.outermost(l, f.body.span));
        const ending = try f.callWithScalars(try l.abiOf(panic), try l.functionOf(panic), &.{}, .@"unreachable");
        // The pad is a part of unwinding whichever block the call it stands behind is in.
        attributes.set(l, .{ .call = ending }, attributes.function_index, "cold");
        _ = llvm.LLVMBuildUnreachable(l.builder);
        try f.terminate_pads.append(l.arena, .{ .panic = panic, .block = pad });
        return pad;
    }

    /// The memory the landing pads of the function leave what they caught in.
    fn caughtSlot(f: *Function) Address {
        if (f.caught) |slot| return slot;
        const l = f.l;
        const ty = l.caughtType();
        const slot = f.alloca(ty, llvm.LLVMABIAlignmentOfType(llvm.LLVMGetModuleDataLayout(l.module), ty));
        f.caught = slot;
        return slot;
    }

    /// The location a call passes to a callee that asks where it is called from: where the call is written, or what
    /// the caller of this function passed, when this function asks too.
    pub fn locationOf(f: *Function, location: *const schema.CallerLocation) codegen.Error!llvm.LLVMValueRef {
        switch (location.*) {
            .inherited => return f.caller_location orelse {
                return f.l.malformed("a call passes on a caller's location the function is not given", .{});
            },
            .@"const" => |constant| {
                const operand: schema.Operand = .{ .constant = constant };
                return (try f.scalarOf(&operand, .pointer)).value;
            },
        }
    }

    /// Calls a function the compiler calls on its own: a panic function or drop glue, which take scalars and return
    /// nothing. `args` are the values LLVM is passed, one for a scalar and two for a pair of them.
    fn callWithScalars(
        f: *Function,
        fn_abi: *const schema.FnAbi,
        callee: llvm.LLVMValueRef,
        args: []const llvm.LLVMValueRef,
        unwind: schema.UnwindAction,
    ) codegen.Error!llvm.LLVMValueRef {
        const l = f.l;
        if (try abi.classify(l, &fn_abi.ret) != .ignore) return l.malformed("a function the compiler calls returns a value", .{});
        var count: usize = 0;
        for (fn_abi.args) |*arg| count += switch (try abi.classify(l, arg)) {
            .ignore => 0,
            .direct => 1,
            .pair => 2,
            .cast, .indirect => return l.malformed("a function the compiler calls takes a value that is not a scalar", .{}),
        };
        if (count != args.len) return l.malformed("the compiler passes {d} values to an ABI of {d}", .{ args.len, count });
        return f.callOrInvoke(fn_abi, callee, args, unwind);
    }

    fn lowerReturn(f: *Function) codegen.Error!void {
        const l = f.l;
        const slot = f.slots[0];
        _ = switch (f.ret) {
            // A result returned in memory has been written where the caller wants it all along.
            .ignore, .indirect => llvm.LLVMBuildRetVoid(l.builder),
            .direct => |kind| returned: {
                const result = switch (try f.readPlace(slot)) {
                    .scalar => |scalar| scalar,
                    else => return l.malformed("a function returns a scalar its return place does not hold", .{}),
                };
                if (!std.meta.eql(result.kind.primitive, kind.primitive)) {
                    return l.malformed("a function returns a value of another kind than its ABI names", .{});
                }
                break :returned llvm.LLVMBuildRet(l.builder, result.value);
            },
            .pair => |pair| returned: {
                const a, const b = try f.loadPair(slot.address, pair);
                const both = llvm.LLVMGetPoison(llvm.LLVMGetReturnType(llvm.LLVMGlobalGetValueType(f.value)));
                const first = llvm.LLVMBuildInsertValue(l.builder, both, a.value, 0, "");
                break :returned llvm.LLVMBuildRet(l.builder, llvm.LLVMBuildInsertValue(l.builder, first, b.value, 1, ""));
            },
            .cast => |cast| llvm.LLVMBuildRet(l.builder, f.toCast(slot, cast)),
        };
    }

    fn lowerCall(f: *Function, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!void {
        const l = f.l;
        const fn_abi = calledThrough(l.source, call) orelse switch (call.callee) {
            // rustc has no body for it: what it does is for the code generator to know.
            .intrinsic => |*intrinsic| return intrinsics.lower(f, call, intrinsic),
            // The only other callee without an ABI, as the validator has checked.
            .llvm_intrinsic => |intrinsic| return intrinsics.lowerLlvm(f, call, intrinsic.name),
            else => return l.malformed("a call without an ABI", .{}),
        };

        // What the call passes, one entry per argument of the ABI. A `rust-call` call names the arguments of the
        // callee as one tuple, the last operand, and passes its fields.
        var passing: std.ArrayList(Passing) = .empty;
        if (call.rust_call and call.args.len == 0) return l.malformed("a `rust-call` call without the tuple of its arguments", .{});
        const whole = call.args[0 .. call.args.len - @intFromBool(call.rust_call)];
        // A trait object passed by value to a method called through its vtable (`Box<dyn FnOnce()>` calling the
        // closure in it): the place has no size of its own, and the method is passed its address alone.
        const unsized_receiver = try f.unsizedReceiver(call);
        for (whole, 0..) |*operand, index| {
            const value: Read = if (index == 0 and unsized_receiver != null) .nothing else try f.read(operand);
            try passing.append(l.arena, .{ .value = value, .given_up = operand.* == .move });
        }
        if (call.rust_call) try f.spread(&passing, &call.args[whole.len]);
        // A callee that asks where it is called from is passed that after its own arguments.
        if (fn_abi.args.len != passing.items.len + @intFromBool(call.caller_location != null)) {
            return l.malformed("a call passes {d} arguments to an ABI of {d}", .{ passing.items.len, fn_abi.args.len });
        }

        const destination = try f.placeOf(&call.destination);
        const returned = try abi.classify(l, &fn_abi.ret);
        if (returned != .ignore and l.layoutOf(fn_abi.ret.layout).size != destination.layout.size) {
            return l.malformed("a call returns a value of another size than its destination", .{});
        }

        var args: std.ArrayList(llvm.LLVMValueRef) = .empty;
        // Where the callee writes a result it returns in memory: the destination itself when that will do.
        var result_memory: ?Address = null;
        if (returned == .indirect) {
            const required = destination.layout.@"align";
            // A call that does not return has no destination worth the name.
            const memory = if (call.target != null and destination.address.alignment >= required)
                destination.address
            else
                f.alloca(types.bytes(l, destination.layout.size), required);
            try args.append(l.arena, memory.pointer);
            result_memory = memory;
        }

        // How many of the arguments the callee itself has taken care of.
        var passed: usize = 0;
        const callee = switch (call.callee) {
            .direct => |direct| try l.functionOf(direct.symbol),
            .indirect => (try f.scalarOf(&call.func, .pointer)).value,
            // The body rustc has for an intrinsic a backend may leave alone does what the intrinsic does. One
            // without a body has been taken care of above.
            .intrinsic => |intrinsic| try l.functionOf(intrinsic.fallback.?),
            .llvm_intrinsic => |intrinsic| return l.unsupported("the LLVM intrinsic `{s}`", .{intrinsic.name}),
            .virtual => |virtual| method: {
                if (passing.items.len == 0) return l.malformed("a call through a vtable without a receiver", .{});
                if (unsized_receiver) |receiver| {
                    const data: Value = .{ .value = receiver.address.pointer, .kind = .{ .primitive = .{ .pointer = .{ .address_space = 0 } }, .valid_range = null } };
                    try f.passedAsThinPointer(&fn_abi.args[0], data);
                    try args.append(l.arena, data.value);
                    passed = 1;
                    break :method try f.vtableEntry(receiver.extra.?, virtual.index);
                }
                const receiver = switch (passing.items[0].value) {
                    .memory => |receiver| receiver,
                    else => return l.malformed("a call through a vtable with a receiver that is no wide pointer", .{}),
                };
                const pair = switch (receiver.layout.repr) {
                    .scalar_pair => |pair| pair,
                    // A trait object passed by value.
                    else => return l.unsupported("a call through a vtable with a receiver that is not a pointer", .{}),
                };
                const data, const vtable = try f.loadPair(receiver.address, pair);
                // The method takes the address alone: which type is behind it is settled by the vtable it came from.
                try f.passedAsThinPointer(&fn_abi.args[0], data);
                try args.append(l.arena, data.value);
                passed = 1;
                break :method try f.vtableEntry(vtable, virtual.index);
            },
        };
        for (fn_abi.args[passed..passing.items.len], passing.items[passed..]) |*arg, value| try f.passArgument(&args, arg, value);
        if (call.caller_location) |*location| {
            try f.passedAsPointer(&fn_abi.args[passing.items.len]);
            try args.append(l.arena, try f.locationOf(location));
        }

        // The call is on the line that names the callee, which need not be the line a chain of method calls begins
        // on. What was built for the arguments is the work of the expression as a whole.
        f.locate(call.fn_span, f.body.blocks[f.at.?.block].terminator.scope);
        const result = try f.callOrInvoke(fn_abi, callee, args.items, call.unwind);

        const target = call.target orelse {
            _ = llvm.LLVMBuildUnreachable(l.builder);
            return;
        };
        switch (returned) {
            .ignore => {},
            .direct => |kind| try f.write(destination, .{ .scalar = .{ .value = result, .kind = kind } }),
            .pair => |pair| try f.storePair(
                destination.address,
                pair,
                .{ .value = llvm.LLVMBuildExtractValue(l.builder, result, 0, ""), .kind = pair.a },
                .{ .value = llvm.LLVMBuildExtractValue(l.builder, result, 1, ""), .kind = pair.b },
            ),
            .cast => |cast| f.fromCast(result, cast, destination),
            .indirect => if (result_memory.?.pointer != destination.address.pointer) {
                f.copyBytes(destination.address, result_memory.?, destination.layout.size);
            },
        }
        _ = llvm.LLVMBuildBr(l.builder, f.blocks[target.index()]);
    }

    /// The receiver of a call through a vtable when it is a trait object itself, passed by value, rather than a
    /// pointer to one.
    fn unsizedReceiver(f: *Function, call: *const @FieldType(schema.TerminatorKind, "call")) codegen.Error!?Place {
        if (call.callee != .virtual or call.args.len == 0) return null;
        const place = switch (call.args[0]) {
            .copy, .move => |*place| try f.placeOf(place),
            else => return null,
        };
        if (!unsized(place.layout)) return null;
        if (f.l.typeOf(f.tailOf(place.ty)).kind != .dynamic or place.extra == null) {
            return f.l.unsupported("passing a value of the unsized type `{f}`", .{f.l.typeLabel(place.ty)});
        }
        return place;
    }

    /// One value a call passes.
    const Passing = struct {
        value: Read,
        /// Whether the caller is done with the value, which is what a moved operand says.
        given_up: bool,
    };

    /// Appends the fields of the tuple a `rust-call` call ends with: its callee takes them as arguments of their own.
    fn spread(f: *Function, passing: *std.ArrayList(Passing), operand: *const schema.Operand) codegen.Error!void {
        const l = f.l;
        const tuple = try f.typed(operand);
        const id = tuple.ty orelse return l.malformed("a `rust-call` call ends with the answer to a runtime check", .{});
        const fields = switch (l.typeOf(id).kind) {
            .tuple => |declared| declared.fields,
            else => return l.malformed("a `rust-call` call ends with `{f}`, which is not a tuple", .{l.typeLabel(id)}),
        };
        const whole: ?Place = switch (tuple.read) {
            .nothing => null,
            .memory => |in| in,
            // The fields are found by their offsets, which a value in a register does not have.
            .scalar => in_memory: {
                const slot = try f.local(id);
                try f.write(slot, tuple.read);
                break :in_memory slot;
            },
        };
        for (fields, 0..) |field, index| {
            const value: Read = if (whole) |place| try f.readPlace(try f.fieldOf(place, @intCast(index), field)) else .nothing;
            // A field is a part of a value, and what becomes of the rest is not known here.
            try passing.append(l.arena, .{ .value = value, .given_up = false });
        }
    }

    /// Appends what a call passes for one argument, in the form its pass mode asks for.
    fn passArgument(
        f: *Function,
        args: *std.ArrayList(llvm.LLVMValueRef),
        arg: *const schema.ArgAbi,
        passing: Passing,
    ) codegen.Error!void {
        const l = f.l;
        const layout = l.layoutOf(arg.layout);
        switch (try abi.classify(l, arg)) {
            .ignore => {},
            .direct => |kind| {
                const passed = try f.scalarIn(passing.value, null);
                if (!std.meta.eql(passed.kind.primitive, kind.primitive)) {
                    return l.malformed("a call passes a value of another kind than its ABI names", .{});
                }
                try args.append(l.arena, passed.value);
            },
            .pair => |pair| {
                const place = try f.inMemory(passing.value, arg, layout.@"align");
                const a, const b = try f.loadPair(place.address, pair);
                try args.append(l.arena, a.value);
                try args.append(l.arena, b.value);
            },
            .cast => |cast| try args.append(l.arena, f.toCast(try f.inMemory(passing.value, arg, layout.@"align"), cast)),
            .indirect => |indirect| {
                const required = @max(indirect.alignment, layout.@"align");
                const value = passing.value;
                // The callee may change the memory it is given. A moved value is given up, so its own memory will
                // do; a copied one or a constant has to stay as it is, and gets a copy made for the call.
                const own = passing.given_up and value == .memory and value.memory.address.alignment >= required;
                const place = if (own)
                    try f.inMemory(value, arg, required)
                else
                    try f.copied(value, arg, required);
                try args.append(l.arena, place.address.pointer);
            },
        }
    }

    /// A value where a pass mode needs it, in memory: where it already is, or in new memory if it is not in any.
    fn inMemory(f: *Function, value: Read, arg: *const schema.ArgAbi, alignment: u64) codegen.Error!Place {
        const l = f.l;
        switch (value) {
            .memory => |place| {
                if (place.layout.size != l.layoutOf(arg.layout).size) {
                    return l.malformed("a call passes a value of another size than its ABI names", .{});
                }
                return place;
            },
            .nothing, .scalar => return f.copied(value, arg, alignment),
        }
    }

    /// A value in memory made for it.
    fn copied(f: *Function, value: Read, arg: *const schema.ArgAbi, alignment: u64) codegen.Error!Place {
        const l = f.l;
        const layout = l.layoutOf(arg.layout);
        const place: Place = .{ .address = f.alloca(try types.memory(l, layout), alignment), .ty = arg.ty, .layout = layout };
        try f.write(place, value);
        return place;
    }

    /// The registers of a `cast` pass mode, filled with the bytes of a value.
    ///
    /// The value goes through memory of the registers' type: that type may be larger than the value, with padding
    /// the value does not have, or smaller, and reading it straight from the value's memory would read past its end.
    fn toCast(f: *Function, from: Place, cast: llvm.LLVMTypeRef) llvm.LLVMValueRef {
        const l = f.l;
        const scratch = f.alloca(cast, types.abiAlignment(l, cast));
        f.copyBytes(scratch, from.address, @min(from.layout.size, types.allocSize(l, cast)));
        const loaded = llvm.LLVMBuildLoad2(l.builder, cast, scratch.pointer, "");
        llvm.LLVMSetAlignment(loaded, @intCast(scratch.alignment));
        return loaded;
    }

    /// The other direction: the bytes of a value that arrived in the registers of a `cast` pass mode.
    fn fromCast(f: *Function, value: llvm.LLVMValueRef, cast: llvm.LLVMTypeRef, into: Place) void {
        const l = f.l;
        const scratch = f.alloca(cast, types.abiAlignment(l, cast));
        const stored = llvm.LLVMBuildStore(l.builder, value, scratch.pointer);
        llvm.LLVMSetAlignment(stored, @intCast(scratch.alignment));
        f.copyBytes(into.address, scratch, @min(into.layout.size, types.allocSize(l, cast)));
    }

    /// An operand read, with the type it has.
    const Typed = struct {
        read: Read,
        /// Null for the answer to a runtime check, whose type nothing asks for.
        ty: ?schema.TypeId,
    };

    fn typed(f: *Function, operand: *const schema.Operand) codegen.Error!Typed {
        const l = f.l;
        switch (operand.*) {
            // A move leaves its source undefined, which asks nothing of the code that reads it.
            .copy, .move => |*source| {
                const place = try f.placeOf(source);
                if (source.projection.len == 0) if (f.constants[source.local.index()]) |known| {
                    return .{ .read = .{ .scalar = known }, .ty = place.ty };
                };
                return .{ .read = try f.readPlace(place), .ty = place.ty };
            },
            .constant => |*constant| {
                const memory = switch (constant.value) {
                    .zero_sized => return .{ .read = .nothing, .ty = constant.ty },
                    .memory => |*memory| memory,
                };
                const layout = try f.sized(constant.ty, "a constant");
                if (layout.size == 0) return .{ .read = .nothing, .ty = constant.ty };
                if (memory.bytes.len / 2 != layout.size) {
                    return l.malformed("a constant of {d} bytes for a type of {d}", .{ memory.bytes.len / 2, layout.size });
                }
                const value: Read = switch (layout.repr) {
                    .scalar => |repr| .{ .scalar = .{ .value = try consts.scalar(l, memory, repr.scalar), .kind = repr.scalar } },
                    else => .{ .memory = .{
                        .address = .{ .pointer = try globals.constant(l, memory, layout.@"align"), .alignment = layout.@"align" },
                        .ty = constant.ty,
                        .layout = layout,
                    } },
                };
                return .{ .read = value, .ty = constant.ty };
            },
            // rustc has already decided the check for this compilation.
            .runtime_checks => |checks| return .{
                .read = .{ .scalar = .{
                    .value = llvm.LLVMConstInt(llvm.LLVMInt1TypeInContext(l.context), @intFromBool(checks.value), 0),
                    .kind = types.boolean,
                } },
                .ty = null,
            },
        }
    }

    pub fn read(f: *Function, operand: *const schema.Operand) codegen.Error!Read {
        return (try f.typed(operand)).read;
    }

    /// The value of an operand that has to be a scalar, of one kind if `kind` names it.
    pub fn scalarOf(f: *Function, operand: *const schema.Operand, kind: ?std.meta.Tag(schema.Primitive)) codegen.Error!Value {
        return f.scalarIn(try f.read(operand), kind);
    }

    fn scalarIn(f: *Function, value: Read, kind: ?std.meta.Tag(schema.Primitive)) codegen.Error!Value {
        const scalar = switch (value) {
            .scalar => |scalar| scalar,
            .nothing => return f.l.malformed("a value without a size where a scalar belongs", .{}),
            .memory => return f.l.malformed("a value that is not a scalar where one belongs", .{}),
        };
        if (kind) |expected| if (scalar.kind.primitive != expected) {
            return f.l.malformed("a `{s}` where a `{s}` belongs", .{ @tagName(scalar.kind.primitive), @tagName(expected) });
        };
        return scalar;
    }

    /// What a pointer or a reference of this type points at.
    fn pointeeOf(f: *Function, pointer: ?schema.TypeId) codegen.Error!schema.TypeId {
        const l = f.l;
        const ty = l.typeOf(pointer orelse return l.malformed("the answer to a runtime check is used as a pointer", .{}));
        return switch (ty.kind) {
            .ref => |ref| ref.pointee,
            .raw_ptr => |raw| raw.pointee,
            else => l.unsupported("a dereference of `{f}`", .{l.typeLabel(pointer.?)}),
        };
    }

    /// The type an unsized type has no size because of: itself, or the last field of the last field of a struct, and
    /// so on. A pointer to the type carries what a pointer to that one would.
    fn tailOf(f: *Function, id: schema.TypeId) schema.TypeId {
        var current = id;
        while (true) {
            const fields: []const schema.TypeId = switch (f.l.typeOf(current).kind) {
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

    pub fn placeOf(f: *Function, place: *const schema.Place) codegen.Error!Place {
        const l = f.l;
        var current = f.slots[place.local.index()];
        for (place.projection) |*element| current = switch (element.*) {
            .deref => try f.pointeeAt(current),
            .field => |field| try f.fieldOf(current, field.index, field.ty),
            .downcast => |downcast| try f.variantOf(current, downcast.variant),
            .index => |index| at: {
                const array = try f.arrayOf(current);
                const position = try f.scalarIn(try f.readPlace(f.slots[index.local.index()]), .int);
                // MIR asserts that the index is in bounds before it uses it.
                break :at elementAt(l, current, array, position.value);
            },
            // MIR has checked `min_length` where the length is not in the type.
            .constant_index => |constant| at: {
                const array = try f.arrayOf(current);
                switch (array.count) {
                    .fixed => |count| {
                        const valid = if (constant.from_end) constant.offset != 0 and constant.offset <= count else constant.offset < count;
                        if (valid) break :at nth(l, current, array, if (constant.from_end) count - constant.offset else constant.offset);
                        // rustc's MIR optimizer turns `a[i]` with a constant `i` into this projection whether or not
                        // `i` is in bounds, behind the bounds check that panics when it is not: the access never runs,
                        // but it is compiled, as rustc compiles it, from the index as it is.
                        const index = if (constant.from_end) count -% constant.offset else constant.offset;
                        break :at elementAt(l, current, array, llvm.LLVMConstInt(llvm.LLVMInt64TypeInContext(l.context), index, 0));
                    },
                    .carried => |len| {
                        const offset = llvm.LLVMConstInt(llvm.LLVMTypeOf(len.value), constant.offset, 0);
                        const index = if (constant.from_end) llvm.LLVMBuildNUWSub(l.builder, len.value, offset, "") else offset;
                        break :at elementAt(l, current, array, index);
                    },
                }
            },
            .subslice => |part| kept: {
                const array = try f.arrayOf(current);
                const len = switch (array.count) {
                    .carried => |len| len,
                    .fixed => {
                        const sub = array_subslice.resolve(l.source.types, l.source.layouts, current.ty, part.from, part.to, part.from_end) catch |err| return switch (err) {
                            error.Malformed => l.malformed("invalid fixed-array subslice bounds or layout", .{}),
                            error.Unsupported => l.unsupported("a fixed-array subslice without an exact result type", .{}),
                        };
                        break :kept .{ .address = current.address.offset(l, sub.offset), .ty = sub.ty, .layout = sub.layout };
                    },
                };
                if (!part.from_end) return l.malformed("a part of a slice whose end is counted from its start", .{});
                const dropped = std.math.add(u64, part.from, part.to) catch return l.malformed("a part of a slice without {d} and {d} elements", .{ part.from, part.to });
                const word = llvm.LLVMTypeOf(len.value);
                const first = elementAt(l, current, array, llvm.LLVMConstInt(word, part.from, 0));
                break :kept .{
                    .address = first.address,
                    .ty = current.ty,
                    .layout = current.layout,
                    .extra = .{
                        .value = llvm.LLVMBuildNUWSub(l.builder, len.value, llvm.LLVMConstInt(word, dropped, 0), ""),
                        .kind = .{ .primitive = len.kind.primitive, .valid_range = null },
                    },
                };
            },
            else => |*other| return l.unsupported("a place through `{s}`", .{@tagName(other.*)}),
        };
        return current;
    }

    /// What the pointer or the reference in a place points at.
    fn pointeeAt(f: *Function, pointer: Place) codegen.Error!Place {
        const l = f.l;
        const target = try f.pointeeOf(pointer.ty);
        const layout = try f.laidOut(target, "a place");
        const name = l.typeLabel(target);
        switch (try f.readPlace(pointer)) {
            .scalar => |thin| {
                if (thin.kind.primitive != .pointer) return l.malformed("a dereference of a `{s}`", .{@tagName(thin.kind.primitive)});
                // An `extern type`: what is behind the pointer is for foreign code to know.
                if (unsized(layout)) return l.unsupported("a place of the type `{f}`, whose size nothing here knows", .{name});
                return .{ .address = .{ .pointer = thin.value, .alignment = layout.@"align" }, .ty = target, .layout = layout };
            },
            .memory => |wide| {
                const pair = switch (wide.layout.repr) {
                    .scalar_pair => |pair| pair,
                    else => return l.malformed("a dereference of a value that is no pointer", .{}),
                };
                if (!unsized(layout)) return l.malformed("a wide pointer to `{f}`, which has a size", .{name});
                // What the pointer carries: a length, or the vtable of the type behind a trait object.
                const expected: std.meta.Tag(schema.Primitive) = switch (l.typeOf(f.tailOf(target)).kind) {
                    .slice, .str => .int,
                    .dynamic => .pointer,
                    else => return l.unsupported("a place of the type `{f}`", .{name}),
                };
                const address, const carried = try f.loadPair(wide.address, pair);
                if (address.kind.primitive != .pointer or carried.kind.primitive != expected) {
                    return l.malformed("a pointer to `{f}` that does not carry what the type asks for", .{name});
                }
                return .{ .address = .{ .pointer = address.value, .alignment = layout.@"align" }, .ty = target, .layout = layout, .extra = carried };
            },
            .nothing => return l.malformed("a dereference of a value without a size", .{}),
        }
    }

    /// The field of a struct, a tuple or a union, or of the variant an enum is seen as.
    fn fieldOf(f: *Function, parent: Place, index: u32, ty: schema.TypeId) codegen.Error!Place {
        const l = f.l;
        const layout = try f.laidOut(ty, "a field");
        const offset = try f.fieldOffset(parent, index);
        if (unsized(layout)) {
            // Only the last field of a struct may have no size, and what a pointer to the struct carries is about
            // that field.
            const extra = parent.extra orelse return l.malformed("an unsized field of a value that has a size", .{});
            // Where a trait object starts after other fields depends on its alignment, which only its vtable knows:
            // the offset the layout has for it is rounded up to that, capped by how the parent is packed
            // (`project_field` in rustc's backends). Whatever the rounding, the result stays a multiple of every
            // power of two the unrounded offset is a multiple of.
            if (offset != 0 and l.typeOf(f.tailOf(ty)).kind == .dynamic) {
                const word = types.pointerSized(l);
                _, var alignment = try intrinsics.sizeAndAlign(f, ty, extra);
                const pack: ?u64 = switch (l.typeOf(parent.ty).kind) {
                    .adt => |adt| adt.pack,
                    else => null,
                };
                if (pack) |packed_to| alignment = l.callIntrinsic("llvm.umin", &.{word}, &.{ alignment, llvm.LLVMConstInt(word, packed_to, 0) });
                var start = intrinsics.roundUp(l, llvm.LLVMConstInt(word, offset, 0), alignment);
                const pointer = llvm.LLVMBuildInBoundsGEP2(l.builder, llvm.LLVMInt8TypeInContext(l.context), parent.address.pointer, &start, 1, "");
                const address: Address = .{ .pointer = pointer, .alignment = @min(parent.address.alignment, lowestBit(offset)) };
                return .{ .address = address, .ty = ty, .layout = layout, .extra = extra };
            }
            return .{ .address = parent.address.offset(l, offset), .ty = ty, .layout = layout, .extra = extra };
        }
        if (offset > parent.layout.size or parent.layout.size - offset < layout.size) {
            return l.malformed("a field that does not fit into its value", .{});
        }
        return .{ .address = parent.address.offset(l, offset), .ty = ty, .layout = layout };
    }

    /// Where a field starts in its value.
    fn fieldOffset(f: *Function, parent: Place, index: u32) codegen.Error!u64 {
        const l = f.l;
        const name = l.typeLabel(parent.ty);
        if (absent(parent)) {
            // `variantOf` has checked that the type has the variant. Its fields hold nothing, and rustc puts them
            // all where the value starts.
            const count = switch (l.typeOf(parent.ty).kind) {
                .adt => |adt| adt.variants[parent.variant.?].fields.len,
                // The type of a coroutine does not list the fields of its states.
                else => return 0,
            };
            if (index >= count) return l.malformed("field {d} of a variant with {d} fields", .{ index, count });
            return 0;
        }
        const offsets = switch (parent.layout.variants) {
            .single => {
                switch (parent.layout.fields) {
                    .arbitrary => |fields| return if (index < fields.offsets.len) fields.offsets[index] else {
                        return l.malformed("field {d} of a value with {d} fields", .{ index, fields.offsets.len });
                    },
                    // Every field of a union starts where the union does.
                    .@"union" => |fields| return if (index < fields.count) 0 else {
                        return l.malformed("field {d} of a union with {d} fields", .{ index, fields.count });
                    },
                    else => |other| return l.unsupported("a field of a value laid out as `{s}`", .{@tagName(other)}),
                }
            },
            .multiple => |multiple| by_variant: {
                // The layout's own fields are only the tag; of a coroutine, also what it captures, which every state
                // shares and the body reaches without naming a state.
                const variant = parent.variant orelse {
                    if (l.typeOf(parent.ty).kind != .coroutine) return l.unsupported("a field of `{f}` that is of none of its variants", .{name});
                    break :by_variant switch (parent.layout.fields) {
                        .arbitrary => |fields| fields.offsets,
                        else => return l.malformed("the coroutine `{f}` is not laid out as a struct", .{name}),
                    };
                };
                if (variant >= multiple.variants.len) return l.malformed("`{f}` has no layout for variant {d}", .{ name, variant });
                break :by_variant multiple.variants[variant].offsets;
            },
            .empty => return l.unsupported("a field of `{f}`, a type without values", .{name}),
        };
        if (index >= offsets.len) return l.malformed("field {d} of a variant with {d} fields", .{ index, offsets.len });
        return offsets[index];
    }

    fn arrayOf(f: *Function, place: Place) codegen.Error!Array {
        const l = f.l;
        const ty = l.typeOf(place.ty);
        const element, const is_slice = switch (ty.kind) {
            .array => |array| .{ array.elem, false },
            .slice => |slice| .{ slice.elem, true },
            else => return l.unsupported("an element of `{f}`", .{l.typeLabel(place.ty)}),
        };
        const shape = switch (place.layout.fields) {
            .array => |array| array,
            else => return l.malformed("`{f}` is not laid out as an array", .{l.typeLabel(place.ty)}),
        };
        const layout = try f.sized(element, "an element");
        if (layout.size > shape.stride) return l.malformed("the elements of `{f}` overlap", .{l.typeLabel(place.ty)});
        if (is_slice) {
            const len = place.extra orelse return l.malformed("a slice without a length", .{});
            return .{ .element = element, .layout = layout, .stride = shape.stride, .count = .{ .carried = len } };
        }
        if (shape.count != 0 and shape.stride > place.layout.size / shape.count) {
            return l.malformed("the elements of `{f}` do not fit into it", .{l.typeLabel(place.ty)});
        }
        return .{ .element = element, .layout = layout, .stride = shape.stride, .count = .{ .fixed = shape.count } };
    }

    fn readPlace(f: *Function, place: Place) codegen.Error!Read {
        if (unsized(place.layout)) return f.l.unsupported("a value of the unsized type `{f}`", .{f.l.typeLabel(place.ty)});
        if (place.layout.size == 0) return .nothing;
        return switch (place.layout.repr) {
            .scalar => |repr| .{ .scalar = try f.loadScalar(place.address, repr.scalar) },
            else => .{ .memory = place },
        };
    }

    pub fn write(f: *Function, into: Place, value: Read) codegen.Error!void {
        const l = f.l;
        if (unsized(into.layout)) return l.unsupported("a value of the unsized type `{f}`", .{l.typeLabel(into.ty)});
        switch (value) {
            .nothing => if (into.layout.size != 0) {
                return l.malformed("a value without a size is assigned to a place that has one", .{});
            },
            .scalar => |scalar| switch (into.layout.repr) {
                .scalar => |repr| {
                    try f.storeScalar(scalar, into.address, repr.scalar);
                    f.keepConstant(into, scalar.value, repr.scalar);
                },
                else => return l.malformed("a scalar is assigned to a place that holds none", .{}),
            },
            .memory => |from| {
                if (from.layout.size != into.layout.size) {
                    return l.malformed("a value of {d} bytes is assigned to a place of {d}", .{ from.layout.size, into.layout.size });
                }
                f.copyBytes(into.address, from.address, into.layout.size);
            },
        }
    }

    /// Remembers what the local being assigned holds, if `into` is the whole of it and the value is an integer
    /// constant. It is stored as well: a debugger and a read of a part of the local find it in memory.
    fn keepConstant(f: *Function, into: Place, value: llvm.LLVMValueRef, kind: schema.Scalar) void {
        const index = f.assigning orelse return;
        const slot = &f.slots[index];
        if (into.address.pointer != slot.address.pointer or into.layout != slot.layout) return;
        if (llvm.LLVMIsAConstantInt(value) == null) return;
        f.constants[index] = .{ .value = value, .kind = kind };
    }

    /// MIR never assigns a value to a place that overlaps it, which is what `memcpy` asks for.
    fn copyBytes(f: *Function, into: Address, from: Address, size: u64) void {
        const l = f.l;
        if (size == 0) return;
        _ = llvm.LLVMBuildMemCpy(
            l.builder,
            into.pointer,
            @intCast(into.alignment),
            from.pointer,
            @intCast(from.alignment),
            llvm.LLVMConstInt(types.pointerSized(l), size, 0),
        );
    }

    fn loadScalar(f: *Function, from: Address, kind: schema.Scalar) codegen.Error!Value {
        const l = f.l;
        const loaded = llvm.LLVMBuildLoad2(l.builder, try types.scalar(l, kind, .memory), from.pointer, "");
        llvm.LLVMSetAlignment(loaded, @intCast(from.alignment));
        return .{ .value = types.toImmediate(l, loaded, kind), .kind = kind };
    }

    /// Stores a scalar where one of the kind `kind` belongs.
    fn storeScalar(f: *Function, value: Value, into: Address, kind: schema.Scalar) codegen.Error!void {
        const l = f.l;
        // LLVM would not notice: with opaque pointers a store of any type through any pointer is valid IR.
        if (!std.meta.eql(value.kind.primitive, kind.primitive)) {
            return l.malformed("a value of one kind is assigned to a place of another", .{});
        }
        const stored = llvm.LLVMBuildStore(l.builder, types.toMemory(l, value.value, kind), into.pointer);
        llvm.LLVMSetAlignment(stored, @intCast(into.alignment));
    }

    pub fn loadPair(f: *Function, from: Address, pair: abi.Passed.Pair) codegen.Error![2]Value {
        return .{ try f.loadScalar(from, pair.a), try f.loadScalar(from.offset(f.l, pair.b_offset), pair.b) };
    }

    pub fn storePair(f: *Function, into: Address, pair: abi.Passed.Pair, a: Value, b: Value) codegen.Error!void {
        try f.storeScalar(a, into, pair.a);
        try f.storeScalar(b, into.offset(f.l, pair.b_offset), pair.b);
    }
};

/// By local: whether one statement assigns the whole of it and nothing else can write to it, so that every read finds
/// what that statement gave it. An argument comes with a value, and a local whose address is taken, one written in
/// part and one a terminator writes are left out: more could be said of them, but it is constants this is for.
fn assignedOnce(arena: std.mem.Allocator, body: *const schema.Body) error{OutOfMemory}![]const bool {
    const Writes = enum { none, one, more };
    const writes = try arena.alloc(Writes, body.locals.len);
    @memset(writes[0 .. 1 + body.arg_count], .more);
    @memset(writes[1 + body.arg_count ..], .none);
    for (body.blocks) |*block| {
        for (block.statements) |*statement| switch (statement.kind) {
            .assign => |*assign| {
                const written = &writes[assign.place.local.index()];
                written.* = if (written.* == .none and assign.place.projection.len == 0) .one else .more;
                switch (assign.rvalue) {
                    inline .ref, .reborrow, .address_of => |*taken| writes[taken.place.local.index()] = .more,
                    else => {},
                }
            },
            .set_discriminant => |*set| writes[set.place.local.index()] = .more,
            .storage_live, .storage_dead, .assume, .copy_nonoverlapping => {},
        };
        switch (block.terminator.kind) {
            .call => |*call| writes[call.destination.local.index()] = .more,
            .drop => |*drop| writes[drop.place.local.index()] = .more,
            .inline_asm => |*assembly| for (assembly.operands) |*operand| if (operand.out_place) |*out| {
                writes[out.local.index()] = .more;
            },
            else => {},
        }
    }
    const once = try arena.alloc(bool, body.locals.len);
    for (once, writes) |*single, written| single.* = written == .one;
    return once;
}

/// Where the switch a block ends with goes when what it switches on is known now, and null when it is not or the
/// block ends otherwise.
///
/// This has to find exactly what rustc finds (`try_const_mono_switchint`): rustc leaves out the functions that only
/// the other sides of such a switch call, so a block this took for one that can run would call what nobody defines.
pub fn decided(source: *const schema.Module, block: *const schema.Block) ?schema.BlockId {
    const switch_int = switch (block.terminator.kind) {
        .switch_int => |*switch_int| switch_int,
        else => return null,
    };
    const value: u128 = switch (switch_int.discr) {
        // The answer to a runtime check, which rustc has given.
        .runtime_checks => |checks| @intFromBool(checks.value),
        .constant => |*constant| bitsOf(source, constant) orelse return null,
        // A constant condition reaches the switch through a local: `_1 = const _; switchInt(move _1)`.
        .copy, .move => |discr| assigned: {
            var index = block.statements.len;
            const last = while (index > 0) {
                index -= 1;
                switch (block.statements[index].kind) {
                    .storage_live, .storage_dead => {},
                    .assign => |*assign| break assign,
                    else => return null,
                }
            } else return null;
            if (discr.projection.len != 0 or last.place.projection.len != 0 or last.place.local != discr.local) return null;
            break :assigned switch (last.rvalue) {
                .use => |operand| switch (operand) {
                    .constant => |*constant| bitsOf(source, constant) orelse return null,
                    else => return null,
                },
                else => return null,
            };
        },
    };
    for (switch_int.branches) |branch| if (branch.value == value) return branch.target;
    return switch_int.otherwise;
}

/// The bits of a constant that is an integer written out in full, and null for any other.
pub fn bitsOf(source: *const schema.Module, constant: *const schema.Const) ?u128 {
    const memory = switch (constant.value) {
        .memory => |*memory| memory,
        .zero_sized => return null,
    };
    const size = memory.bytes.len / 2;
    if (memory.relocs.len != 0 or size == 0 or size > @sizeOf(u128)) return null;
    if (std.mem.find(u8, memory.bytes, "__") != null) return null;
    const low, const high = consts.integerOf(source, memory, 0, size);
    return @as(u128, high) << 64 | low;
}

/// The element of an array at an index known now.
fn nth(l: *const Lowering, place: Place, array: Array, index: u64) Place {
    return .{ .address = place.address.offset(l, index * array.stride), .ty = array.element, .layout = array.layout };
}

/// The element of an array or a slice at an index that is a value of the program.
fn elementAt(l: *const Lowering, place: Place, array: Array, index: llvm.LLVMValueRef) Place {
    var indices = [_]llvm.LLVMValueRef{index};
    return .{
        .address = .{
            .pointer = llvm.LLVMBuildInBoundsGEP2(l.builder, types.bytes(l, array.stride), place.address.pointer, &indices, indices.len, ""),
            .alignment = if (array.stride == 0) place.address.alignment else @min(place.address.alignment, lowestBit(array.stride)),
        },
        .ty = array.element,
        .layout = array.layout,
    };
}
