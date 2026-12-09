//! Opt-in audit of this process's native and LLVM codegen work. A successful summary is not a whole-build proof:
//! the shim can reuse rustc work products without starting codegen, and other tools (rustc, linker) have their own code.
const std = @import("std");

pub const Event = enum {
    native,
    cache,
    llvm_load,
    llvm_compile,
    llvm_helpers,
    llvm_inspect,
    llvm_version,
};

const event_count = @typeInfo(Event).@"enum".field_names.len;

pub const Audit = struct {
    // Set once by the main thread before codegen starts.
    enabled: bool = false,
    units: usize = 0,
    success: bool = false,
    counts: [event_count]std.atomic.Value(usize) = @splat(.init(0)),

    pub fn record(self: *Audit, event: Event) void {
        if (self.enabled) _ = self.counts[@backingInt(event)].fetchAdd(1, .monotonic);
    }

    fn count(self: *const Audit, event: Event) usize {
        return self.counts[@backingInt(event)].load(.monotonic);
    }

    /// Call after all workers have finished. The summary is one line so a Cargo log can retain each invocation.
    pub fn render(self: *const Audit, buffer: []u8) error{NoSpaceLeft}![]u8 {
        return std.fmt.bufPrint(buffer, "zrust-backend-audit-v1: success={d} units={d} native={d} cache={d} llvm_load={d} llvm_compile={d} llvm_helpers={d} llvm_inspect={d} llvm_version={d}", .{
            @intFromBool(self.success), self.units,                self.count(.native),       self.count(.cache),        self.count(.llvm_load),
            self.count(.llvm_compile),  self.count(.llvm_helpers), self.count(.llvm_inspect), self.count(.llvm_version),
        });
    }

    pub fn report(self: *const Audit) void {
        if (!self.enabled) return;
        var buffer: [512]u8 = undefined;
        // The fixed labels and nine bounded integer fields fit in 512 bytes even on a 64-bit host.
        std.debug.print("{s}\n", .{self.render(&buffer) catch unreachable});
    }
};

pub var current: Audit = .{};

test "audit is opt-in and includes every LLVM entry point" {
    var audit: Audit = .{};
    audit.record(.native);
    audit.enabled = true;
    audit.units = 3;
    audit.success = true;
    audit.record(.native);
    audit.record(.native);
    audit.record(.cache);
    inline for (.{ Event.llvm_load, Event.llvm_compile, Event.llvm_helpers, Event.llvm_inspect, Event.llvm_version }) |event| {
        audit.record(event);
    }
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings(
        "zrust-backend-audit-v1: success=1 units=3 native=2 cache=1 llvm_load=1 llvm_compile=1 llvm_helpers=1 llvm_inspect=1 llvm_version=1",
        try audit.render(&buffer),
    );
}
