//! The application never shares a process with rustc. Wait for successful frontend
//! exit before trusting even a complete dump (late diagnostics are possible).
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("main.zig");
const zrmir = @import("zrmir.zig");
const vm = @import("mir/vm.zig");

const usage = "usage: zrust-run-mir [--trace] [--no-jit] [--threshold=N] FILE.rs\n";
const target = "aarch64-apple-darwin";

pub fn main(init: std.process.Init) !u8 {
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) {
        std.debug.print("zrust-run-mir requires {s}\n", .{target});
        return 2;
    }
    var diag: zrmir.Diagnostic = .{};
    return run(init, &diag) catch |err| {
        if (err == error.Usage) std.debug.print("{s}", .{usage}) else {
            std.debug.print("zrust-run-mir: {s}: {s}\n", .{ @errorName(err), diag.message });
        }
        return 2;
    };
}

fn run(init: std.process.Init, diag: *zrmir.Diagnostic) !u8 {
    const arena = init.arena.allocator();
    var options: vm.Options = .{ .io = init.io, .start = .now(init.io, .awake) };
    const args = try init.minimal.args.toSlice(arena);
    var file: ?[]const u8 = null;
    const prefix = "--threshold=";
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--trace")) {
            options.trace = true;
        } else if (std.mem.eql(u8, arg, "--no-jit")) {
            options.jit = false;
        } else if (std.mem.startsWith(u8, arg, prefix)) {
            options.threshold = std.fmt.parseInt(u64, arg[prefix.len..], 10) catch return error.Usage;
            if (options.threshold == 0) return error.Usage;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        } else if (file == null and std.mem.endsWith(u8, arg, ".rs")) {
            // An absolute path cannot be mistaken for a rustc flag or response file.
            file = try std.Io.Dir.cwd().realPathFileAlloc(init.io, arg, arena);
        } else return error.Usage;
    }
    const bin = std.fs.path.dirname(try std.process.executablePathAlloc(init.io, arena)) orelse return error.MissingBin;
    const shim = try std.fs.path.resolve(arena, &.{ bin, "..", "lib", "libzrust_shim.dylib" });
    const argv = try std.mem.concat(arena, []const u8, &.{
        try driver.pinnedRustc(init, arena),
        &.{
            try std.fmt.allocPrint(arena, "-Zcodegen-backend={s}", .{shim}),
            "--edition=2024",
            "--target=" ++ target,
            "--crate-type=bin",
            "-Funsafe-code",
            "-Copt-level=0",
            "-Cdebug-assertions=yes",
            "-Coverflow-checks=no",
            "-Cpanic=abort",
            "-Ccodegen-units=1",
            "-Clinker=/dev/null",
            file orelse return error.Usage,
        },
    });
    var env = try init.environ_map.clone(arena);
    try env.put("ZRUST_ZRMIR_ONLY", "1");
    try env.put("ZRUST_RUN_MIR", "1");
    try env.put("ZRUST_CODEGEN", "/dev/null");
    const child = try std.process.run(arena, init.io, .{ .argv = argv, .environ_map = &env });
    if (child.stderr.len != 0) std.debug.print("{s}", .{child.stderr});
    if (child.term != .exited) return error.FrontendTerminated;
    if (child.term.exited != 0) return child.term.exited;

    // Private shim envelope. The unit itself still uses the checked binary ZRMIR codec.
    const header = @sizeOf(u128) + @sizeOf(u32);
    if (child.stdout.len <= header or !zrmir.binary.isBinary(child.stdout[header..])) return error.MissingMir;
    const export_ns = std.mem.readInt(u128, child.stdout[0..16], .little);
    const exit = std.mem.readInt(u32, child.stdout[16..header], .little);
    if (options.trace) {
        const rss = vm.peakRss(std.c.rusage.CHILDREN);
        options.event("frontend_done", " export_ns={d} rustc_rss={d}", .{ export_ns, rss });
    }
    const module = try zrmir.load(arena, child.stdout[header..], diag);
    if (!std.mem.eql(u8, module.target.triple, target) or module.target.endian != .little or
        module.target.pointer_width != 64 or module.opt_level != .none or module.overflow_checks or
        module.panic_strategy != .abort) return error.UnexpectedProfile;
    return vm.execute(arena, &module, exit, options, diag);
}
