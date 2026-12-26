//! Opt-in processor-time breakdown of one `zrust-codegen` process (`ZRUST_CODEGEN_TIMES`).
//!
//! The steps are the ones a Cargo `--timings` codegen section does not split: decode the module, lower MIR to zjit
//! IR, instruction selection (including register allocation and machine-code emission into the object), write the
//! object file, and LLVM when zjit leaves a unit. Times are summed across threads, so they can exceed the process
//! wall time when more than one module compiles at once.

const std = @import("std");

pub const env = "ZRUST_CODEGEN_TIMES";

/// One step of compiling a module.
pub const Step = enum {
    decode,
    lower,
    isel,
    write,
    llvm,
};

const step_count = @typeInfo(Step).@"enum".field_names.len;

const Dest = union(enum) {
    off,
    stderr,
    file: []const u8,
};

var dest: Dest = .off;
var crate: []const u8 = "-";
var units: usize = 0;
var threads: usize = 1;
var noted = false;
var ns: [step_count]std.atomic.Value(u64) = @splat(.init(0));
var funcs: std.atomic.Value(usize) = .init(0);
var io: std.Io = undefined;
var wall: std.Io.Timestamp = undefined;

fn now() std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake);
}

fn elapsedNs(from: std.Io.Timestamp, to: std.Io.Timestamp) u64 {
    const delta = to.nanoseconds - from.nanoseconds;
    if (delta <= 0) return 0;
    return @intCast(@min(delta, std.math.maxInt(u64)));
}

/// `1` prints on stderr; any other non-empty value is a file the process appends one line to, so a Cargo log that
/// replays compiler stderr still counts each compilation once. Unset or empty is off.
pub fn init(value: ?[]const u8, process_io: std.Io) void {
    const set = value orelse return;
    if (set.len == 0) return;
    dest = if (std.mem.eql(u8, set, "1")) .stderr else .{ .file = set };
    io = process_io;
    wall = now();
}

pub fn enabled() bool {
    return dest != .off;
}

pub fn note(crate_name: []const u8, unit_count: usize, thread_count: usize) void {
    crate = crate_name;
    units = unit_count;
    threads = thread_count;
    noted = true;
}

pub fn add(step: Step, nanos: u64) void {
    if (dest == .off) return;
    _ = ns[@intFromEnum(step)].fetchAdd(nanos, .monotonic);
}

pub fn addFuncs(count: usize) void {
    if (dest == .off) return;
    _ = funcs.fetchAdd(count, .monotonic);
}

/// Starts a span of `step` when timing is on. `end` records the elapsed time; it is safe on a disabled span.
pub fn span(step: Step) Span {
    if (dest == .off) return .{ .step = step, .started = null };
    return .{ .step = step, .started = now() };
}

pub const Span = struct {
    step: Step,
    started: ?std.Io.Timestamp,

    pub fn end(self: *Span) void {
        const started = self.started orelse return;
        add(self.step, elapsedNs(started, now()));
        self.started = null;
    }
};

fn millis(step: Step) u64 {
    return ns[@intFromEnum(step)].load(.monotonic) / std.time.ns_per_ms;
}

/// One line so a Cargo log can retain each invocation.
pub fn render(buffer: []u8, wall_ms: u64) error{NoSpaceLeft}![]u8 {
    return std.fmt.bufPrint(buffer, "zrust-codegen-times-v1: crate={s} units={d} threads={d} funcs={d} wall_ms={d} decode_ms={d} lower_ms={d} isel_ms={d} write_ms={d} llvm_ms={d}", .{
        crate,
        units,
        threads,
        funcs.load(.monotonic),
        wall_ms,
        millis(.decode),
        millis(.lower),
        millis(.isel),
        millis(.write),
        millis(.llvm),
    });
}

pub fn report() void {
    if (dest == .off or !noted) return;
    const wall_ms = elapsedNs(wall, now()) / std.time.ns_per_ms;
    var buffer: [512]u8 = undefined;
    const line = render(&buffer, wall_ms) catch unreachable;
    switch (dest) {
        .off => {},
        .stderr => std.debug.print("{s}\n", .{line}),
        .file => |path| {
            const file = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive }) catch return;
            defer file.close(io);
            const size = (file.stat(io) catch return).size;
            file.writePositionalAll(io, line, size) catch return;
            file.writePositionalAll(io, "\n", size + line.len) catch return;
        },
    }
}

test "times is opt-in and names every internal step" {
    try std.testing.expect(!enabled());
    crate = "hir_ty";
    units = 256;
    threads = 4;
    noted = true;
    _ = ns[@intFromEnum(Step.decode)].fetchAdd(120 * std.time.ns_per_ms, .monotonic);
    _ = ns[@intFromEnum(Step.lower)].fetchAdd(800 * std.time.ns_per_ms, .monotonic);
    _ = ns[@intFromEnum(Step.isel)].fetchAdd(1800 * std.time.ns_per_ms, .monotonic);
    _ = ns[@intFromEnum(Step.write)].fetchAdd(150 * std.time.ns_per_ms, .monotonic);
    _ = funcs.fetchAdd(12000, .monotonic);
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "zrust-codegen-times-v1: crate=hir_ty units=256 threads=4 funcs=12000 wall_ms=2100 decode_ms=120 lower_ms=800 isel_ms=1800 write_ms=150 llvm_ms=0",
        try render(&buffer, 2100),
    );
}
