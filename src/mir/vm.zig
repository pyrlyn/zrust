//! Single-threaded frames. Promotion cannot change the frame that reached the threshold.
const std = @import("std");
const zrmir = @import("../zrmir.zig");
const program = @import("program.zig");
const imports = @import("imports.zig");
const dependency = @import("native.zig");
const promote = @import("promote.zig");

pub const Entry = program.Entry;

pub const Options = struct {
    io: std.Io,
    start: std.Io.Timestamp,
    jit: bool = true,
    trace: bool = false,
    threshold: u64 = 32,

    pub fn event(o: Options, comptime name: []const u8, comptime fmt: []const u8, args: anytype) void {
        if (!o.trace) return;
        o.eventAt(.now(o.io, .awake), name, fmt, args);
    }

    pub fn eventAt(o: Options, stamp: std.Io.Timestamp, comptime name: []const u8, comptime fmt: []const u8, args: anytype) void {
        const ns = o.start.durationTo(stamp).toNanoseconds();
        std.debug.print("mir " ++ name ++ " ns={d}" ++ fmt ++ "\n", .{ns} ++ args);
    }
};

const Vm = struct {
    options: Options,
    module: *const zrmir.schema.Module,
    functions: []program.Function,
    predicate: bool,
    native: ?promote.Native = null,
    selected: bool = false,
    started: bool = false,
    native_calls: u64 = 0,
    library: ?dependency.Library = null,
    calls: [3]u64 = @splat(0),
    status: u8 = 0,

    fn firstStep(vm: *Vm) void {
        if (vm.started) return;
        vm.started = true;
        vm.options.event("first_step", "", .{});
    }

    // A library root can itself be a leaf. Skip wrappers so they cannot
    // consume the only attempt before a hot callee qualifies.
    fn candidate(vm: *const Vm, id: usize, depth: usize) bool {
        if (!vm.predicate) return depth != 0 and promote.eligible(vm.module, id);
        return promote.predicateAbi(vm.module, id) and promote.leaf(vm.functions[id].item);
    }

    fn select(vm: *Vm, id: usize) void {
        vm.selected = true;
        const o = vm.options;
        if (o.jit) {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            var diag: zrmir.Diagnostic = .{};
            o.event("jit_attempt", " id={d} entries={d}", .{ id, vm.functions[id].entries });
            vm.native = promote.compile(scratch.allocator(), vm.module, id, &diag, vm.predicate) catch |err| refused: {
                std.debug.print("zrust-run-mir: JIT refused {s}: {s} {s} (continuing in interpreter)\n", .{
                    vm.module.symbols[vm.functions[id].item.symbol.index()].name, @errorName(err), diag.message,
                });
                break :refused null;
            };
            o.event("jit_done", " ready={d}", .{@intFromBool(vm.native != null)});
        }
        o.event("steady", " id={d}", .{id});
    }

    const max_depth = 64;
    const Error = error{ CallDepthExceeded, Exited, InvalidChar, InvalidBool, UnboundNative };

    fn invoke(vm: *Vm, id: usize, args: []const i32, depth: usize) Error!i32 {
        if (depth >= max_depth) return error.CallDepthExceeded;
        const f = &vm.functions[id];
        f.entries +|= 1;
        if (vm.native) |native| {
            if (native.id == id) {
                const result = try native.call(args[0]);
                vm.native_calls +|= 1;
                if (vm.native_calls == 1) vm.options.event("native_return", " entry={d} arg={d} value={d}", .{ f.entries, args[0], result });
                return result;
            }
        }
        var storage: [program.max_locals]i32 = undefined;
        const frame = storage[0..f.item.body.locals.len];
        @memset(frame, 0);
        @memcpy(frame[1..][0..args.len], args);
        var pc: u32 = 0;
        while (true) {
            const block = &f.blocks[pc];
            for (block.assignments) |a| {
                a.eval(frame);
                vm.firstStep();
            }
            switch (block.end) {
                .jump => |next| pc = next,
                .branch => |br| {
                    const bits: u32 = @bitCast(br.discr.read(frame));
                    pc = for (br.arms) |arm| {
                        if (arm.value == bits) break arm.target.index();
                    } else br.other;
                },
                .call => |call| {
                    var argv: [program.max_args]i32 = undefined;
                    for (call.args, 0..) |v, i| argv[i] = v.read(frame);
                    vm.firstStep();
                    frame[call.dest] = try vm.invoke(call.id, argv[0..call.args.len], depth + 1);
                    pc = call.next;
                },
                .dependency => |call| {
                    vm.firstStep();
                    const arg = call.arg.read(frame);
                    const lib = if (vm.library) |*lib| lib else return error.UnboundNative;
                    const result = try lib.call(call.slot, arg);
                    const i = @backingInt(call.slot);
                    vm.calls[i] +|= 1;
                    if (vm.calls[i] == 1) vm.options.event("dependency_return", " slot={d} arg={d} value={d}", .{ i, arg, result });
                    frame[call.dest] = result;
                    pc = call.next;
                },
                .exit => |v| {
                    vm.status = @truncate(@as(u32, @bitCast(v.read(frame))));
                    vm.firstStep();
                    return error.Exited;
                },
                .ret => {
                    vm.firstStep();
                    if (!vm.selected and f.entries == vm.options.threshold and vm.candidate(id, depth))
                        vm.select(id);
                    return frame[0];
                },
            }
            vm.firstStep();
        }
    }
};

pub fn execute(arena: std.mem.Allocator, module: *const zrmir.schema.Module, entry: Entry, p: program.Program, options: Options, diag: *zrmir.Diagnostic, bindings: ?*const imports.Bindings) !u8 {
    var vm: Vm = .{ .options = options, .module = module, .functions = p.functions, .predicate = entry == .predicate };
    defer if (vm.library) |*lib| lib.close();
    defer if (vm.native) |native| native.code.release();
    if (vm.predicate) {
        options.event("prepared", " functions={d} root={d}", .{ p.functions.len, p.root });
        // Load code only after the complete reachable graph has passed validation.
        if (bindings) |b| {
            const start = std.Io.Timestamp.now(options.io, .awake);
            vm.library = try b.open(arena, options.io, module, diag);
            const stats = vm.library.?.stats;
            options.event("native_bound", " imports={d} bind_ns={d} cache_hit={d} cache_stored={d}" ++
                " cache_lookup_ns={d} cache_store_ns={d} build_ns={d}", .{
                b.count(),
                start.durationTo(.now(options.io, .awake)).toNanoseconds(),
                @intFromBool(stats.hit),
                @intFromBool(stats.stored),
                stats.lookup_ns,
                stats.store_ns,
                stats.build_ns,
            });
        }
        // Publish a complete table only after every scalar returned a valid bool.
        const results = try arena.alloc(u8, 0x110000 - 0x800);
        for (results, 0..) |*result, index| {
            const c: i32 = @intCast(if (index < 0xd800) index else index + 0x800);
            const value = try vm.invoke(p.root, &.{c}, 0);
            if (value != 0 and value != 1) return error.InvalidBool;
            result.* = @intCast(value);
            if (index == 0) options.event("first_result", " arg={d} value={d}", .{ c, value });
        }
        try std.Io.File.stdout().writeStreamingAll(options.io, results);
        if (!options.trace) return 0;
        if (bindings != null) {
            const parser, const lower, const upper = vm.calls;
            options.event("result", " status=0 native_calls={d} inputs={d} dependency_calls={d}" ++
                " parser_calls={d} lower_calls={d} upper_calls={d} runner_rss={d} children_rss={d}", .{
                vm.native_calls,
                results.len,
                parser +| lower +| upper,
                parser,
                lower,
                upper,
                peakRss(std.c.rusage.SELF),
                peakRss(std.c.rusage.CHILDREN),
            });
        } else options.event("result", " status=0 native_calls={d} inputs={d}", .{ vm.native_calls, results.len });
        return 0;
    }
    options.event("prepared", " functions={d}", .{p.functions.len});
    _ = vm.invoke(p.root, &.{}, 0) catch |err| switch (err) {
        error.Exited => 0,
        else => return err,
    };
    if (options.trace) {
        options.event("result", " status={d} native_calls={d}", .{ vm.status, vm.native_calls });
        std.debug.print("mir_memory runner_rss={d}\n", .{peakRss(std.c.rusage.SELF)});
    }
    return vm.status;
}

pub fn peakRss(who: c_int) isize {
    var usage: std.c.rusage = undefined;
    return if (std.c.getrusage(who, &usage) == 0) usage.maxrss else 0;
}
