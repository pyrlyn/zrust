//! Private executable subset. Resolve every call and reject whole bodies up front,
//! including branches that would otherwise be skipped on the current input.
const std = @import("std");
const zrmir = @import("../zrmir.zig");
const s = zrmir.schema;
const promote = @import("promote.zig");
const imports = @import("imports.zig");
const native = @import("native.zig");
const constants = @import("../codegen/consts.zig");

pub const max_args = 2;
pub const max_locals = 256;

pub const Value = union(enum) {
    local: u32,
    immediate: i32,

    pub fn read(self: Value, frame: []const i32) i32 {
        return switch (self) {
            .local => |i| frame[i],
            .immediate => |x| x,
        };
    }
};

const Op = enum { copy, add, sub, mul, bit_and, bit_or, bit_xor, eq, ne, lt, le, gt, ge };
pub const Assignment = struct {
    dest: u32,
    op: Op = .copy,
    left: Value,
    right: Value = .{ .immediate = 0 },

    pub fn eval(a: Assignment, frame: []i32) void {
        const x = a.left.read(frame);
        const y = a.right.read(frame);
        frame[a.dest] = switch (a.op) {
            .copy => x,
            .add => x +% y,
            .sub => x -% y,
            .mul => x *% y,
            .bit_and => x & y,
            .bit_or => x | y,
            .bit_xor => x ^ y,
            .eq => @intFromBool(x == y),
            .ne => @intFromBool(x != y),
            .lt => @intFromBool(x < y),
            .le => @intFromBool(x <= y),
            .gt => @intFromBool(x > y),
            .ge => @intFromBool(x >= y),
        };
    }
};

const Branch = struct { discr: Value, arms: []const s.SwitchBranch, other: u32 };
const Call = struct { id: usize, args: []const Value, dest: u32, next: u32 };
const Dependency = struct { slot: native.Slot, arg: Value, dest: u32, next: u32 };
const End = union(enum) { jump: u32, branch: Branch, call: Call, dependency: Dependency, exit: Value, ret };
pub const Block = struct { assignments: []const Assignment, end: End };
pub const Function = struct {
    item: *const s.Function,
    blocks: []const Block,
    entries: u64 = 0,
};
pub const Entry = union(enum) { binary_exit: u32, predicate: u32 };
pub const Program = struct {
    functions: []Function,
    root: usize,
};

fn local(p: s.Place) !u32 {
    if (p.projection.len != 0) return error.UnsupportedProjection;
    return p.local.index();
}

fn value(m: *const s.Module, operand: s.Operand) !Value {
    switch (operand) {
        inline .copy, .move => |p| return .{ .local = try local(p) },
        .constant => |c| {
            const kind = m.types[c.ty.index()].kind;
            const size: usize = switch (kind) {
                .int => |i| if (i.width == .i32) @sizeOf(i32) else return error.ExpectedI32,
                .char => 4,
                .bool => 1,
                .tuple => |t| if (t.fields.len == 0 and c.value == .zero_sized)
                    return .{ .immediate = 0 }
                else
                    return error.UnsupportedTuple,
                else => return error.UnsupportedConstant,
            };
            if (c.value != .memory) return error.MissingScalar;
            const mem = &c.value.memory;
            if (mem.relocs.len != 0 or mem.bytes.len != 2 * size or std.mem.findScalar(u8, mem.bytes, '_') != null)
                return error.InvalidScalar;
            const bits: u32 = @intCast(constants.integerOf(m, mem, 0, size)[0]);
            if (kind == .char and !promote.validChar(@bitCast(bits))) return error.InvalidChar;
            if (kind == .bool and bits > 1) return error.InvalidBool;
            return .{ .immediate = @bitCast(bits) };
        },
        else => return error.UnsupportedOperand,
    }
}

fn operandType(locals: []const s.Local, operand: s.Operand) !s.TypeId {
    return switch (operand) {
        inline .copy, .move => |p| locals[try local(p)].ty,
        .constant => |c| c.ty,
        else => error.UnsupportedOperand,
    };
}

fn assignment(m: *const s.Module, locals: []const s.Local, dest: u32, rhs: s.Rvalue) !Assignment {
    switch (rhs) {
        .use => |v| return .{ .dest = dest, .left = try value(m, v) },
        .binary_op => |bin| return .{
            .dest = dest,
            .op = std.meta.stringToEnum(Op, @tagName(bin.op)) orelse return error.UnsupportedBinaryOperation,
            .left = try value(m, bin.left),
            .right = try value(m, bin.right),
        },
        .unary_op => |un| {
            // Rust uses Not for both logical negation and integer complement.
            if (un.op == .not and m.types[locals[dest].ty.index()].kind == .bool and
                try operandType(locals, un.operand) == locals[dest].ty)
                return .{ .dest = dest, .left = try value(m, un.operand), .op = .eq };
            if (un.op != .neg) return error.UnsupportedUnaryOperation;
            return .{ .dest = dest, .left = .{ .immediate = 0 }, .op = .sub, .right = try value(m, un.operand) };
        },
        else => return error.UnsupportedRvalue,
    }
}

const Context = struct {
    arena: std.mem.Allocator,
    module: *const s.Module,
    by_symbol: []const ?usize,
    entry: Entry,
    bindings: ?*const imports.Bindings,
    used: *[3]bool,
    diag: *zrmir.Diagnostic,

    fn end(ctx: Context, t: s.TerminatorKind, locals: []const s.Local) !End {
        const m = ctx.module;
        return switch (t) {
            .goto => |g| .{ .jump = g.target.index() },
            .@"return" => .ret,
            .switch_int => |sw| .{ .branch = .{
                .discr = try value(m, sw.discr),
                .arms = sw.branches,
                .other = sw.otherwise.index(),
            } },
            .call => |call| {
                if (call.callee != .direct or call.rust_call or call.caller_location != null or
                    call.unwind == .cleanup) return error.UnsupportedCall;
                const sym = call.callee.direct.symbol.index();
                if (ctx.entry == .binary_exit and sym == ctx.entry.binary_exit) {
                    if (call.args.len != 1 or call.target != null) return error.InvalidExit;
                    return .{ .exit = try value(m, call.args[0]) };
                }
                const id = ctx.by_symbol[sym] orelse {
                    const bindings = ctx.bindings orelse return error.UnsupportedExternalCall;
                    const slot = bindings.slot(sym) orelse return error.UnsupportedExternalCall;
                    if (m.symbols[sym].kind != .@"fn") return error.NativeAbiMismatch;
                    const kind = m.symbols[sym].kind.@"fn";
                    const abi = &m.fn_abis[kind.abi.index()];
                    const attrs = m.fn_attrs[kind.attrs.index()];
                    const dest = try local(call.destination);
                    if (call.abi != kind.abi or call.unwind != .@"unreachable" or
                        !promote.predicateSignature(m, abi) or attrs.target_features.len != 0 or
                        call.args.len != 1 or try operandType(locals, call.args[0]) != abi.args[0].ty or
                        locals[dest].ty != abi.ret.ty)
                        return error.NativeAbiMismatch;
                    ctx.used[@backingInt(slot)] = true;
                    return .{ .dependency = .{
                        .slot = slot,
                        .arg = try value(m, call.args[0]),
                        .dest = dest,
                        .next = (call.target orelse return error.DivergingCall).index(),
                    } };
                };
                if (call.args.len != m.functions[id].body.arg_count or call.args.len > max_args)
                    return error.UnsupportedArguments;
                const args = try ctx.arena.alloc(Value, call.args.len);
                for (args, call.args) |*arg, op| arg.* = try value(m, op);
                return .{ .call = .{
                    .id = id,
                    .args = args,
                    .dest = try local(call.destination),
                    .next = (call.target orelse return error.DivergingCall).index(),
                } };
            },
            else => error.UnsupportedTerminator,
        };
    }

    fn lower(ctx: Context, item: *const s.Function) !Function {
        const body = &item.body;
        if (item.track_caller or body.spread_arg != null or body.arg_count > max_args)
            return error.UnsupportedArguments;
        if (body.locals.len > max_locals) return error.TooManyLocals;
        for (body.locals) |l| switch (ctx.module.types[l.ty.index()].kind) {
            .bool, .never => {},
            .char => if (ctx.entry != .predicate) return error.UnsupportedLocalType,
            .int => |i| if (i.width != .i32) return error.ExpectedI32,
            .tuple => |t| if (t.fields.len != 0) return error.UnsupportedTuple,
            else => return error.UnsupportedLocalType,
        };
        const blocks = try ctx.arena.alloc(Block, body.blocks.len);
        for (body.blocks, blocks, 0..) |bb, *block, index| {
            errdefer ctx.diag.message = std.fmt.allocPrint(ctx.arena, "bb{d}, terminator {s}", .{ index, @tagName(bb.terminator.kind) }) catch "";
            if (bb.cleanup) return error.UnsupportedCleanup;
            var ops: std.ArrayList(Assignment) = .empty;
            for (bb.statements) |stmt| switch (stmt.kind) {
                .storage_live, .storage_dead => {},
                .assign => |a| try ops.append(ctx.arena, try assignment(ctx.module, body.locals, try local(a.place), a.rvalue)),
                else => return error.UnsupportedStatement,
            };
            block.* = .{ .assignments = ops.items, .end = try ctx.end(bb.terminator.kind, body.locals) };
        }
        return .{ .item = item, .blocks = blocks };
    }
};

pub fn prepare(arena: std.mem.Allocator, m: *const s.Module, entry: Entry, diag: *zrmir.Diagnostic, bindings: ?*const imports.Bindings) !Program {
    const by_symbol = try arena.alloc(?usize, m.symbols.len);
    @memset(by_symbol, null);
    for (m.functions, 0..) |f, i| by_symbol[f.symbol.index()] = i;
    const root = switch (entry) {
        .binary_exit => blk: {
            const start = m.entry orelse return error.ExpectedMain;
            const main = by_symbol[start.main.index()] orelse return error.ExpectedLocalMain;
            const body = m.functions[main].body;
            const result = m.types[body.locals[0].ty.index()].kind;
            if (body.arg_count != 0 or result != .tuple or result.tuple.fields.len != 0) return error.ExpectedUnitMain;
            break :blk main;
        },
        .predicate => |symbol| blk: {
            if (m.entry != null or symbol >= by_symbol.len) return error.ExpectedLibraryRoot;
            const id = by_symbol[symbol] orelse return error.ExpectedLibraryRoot;
            if (!promote.predicateAbi(m, id)) return error.ExpectedCharPredicate;
            break :blk id;
        },
    };
    var used: [3]bool = @splat(false);
    const ctx: Context = .{ .arena = arena, .module = m, .by_symbol = by_symbol, .entry = entry, .diag = diag, .bindings = bindings, .used = &used };
    const functions = try arena.alloc(Function, m.functions.len);
    for (functions, m.functions) |*f, *item| {
        f.* = ctx.lower(item) catch |err| {
            diag.message = try std.fmt.allocPrint(arena, "unsupported MIR in {s} {s}", .{ m.symbols[item.symbol.index()].name, diag.message });
            return err;
        };
    }
    if (bindings) |b| {
        for (b.symbols, used) |symbol, seen| if ((symbol != null) != seen) return error.UnusedNativeImport;
    }
    return .{ .functions = functions, .root = root };
}
