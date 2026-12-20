//! The application never shares a process with rustc. Wait for successful frontend
//! exit before trusting even a complete dump (late diagnostics are possible).
const std = @import("std");
const builtin = @import("builtin");
const driver = @import("main.zig");
const zrmir = @import("zrmir.zig");
const checked = @import("mir/checked.zig");
const vm = @import("mir/vm.zig");
const imports = @import("mir/imports.zig");
const cli = @import("rustc_args.zig");
const target = @import("cargo.zig").target;
const toolchain = @import("build_options").rust_toolchain;
const usage =
    "usage: zrust-run-mir [--trace] [--no-jit] [--threshold=N] FILE.rs\n" ++
    "       zrust-run-mir [options] --manifest-path=PATH --package=PKG --root=CRATE::FUNCTION [--mir-cache=PRIVATE_DIR]\n" ++
    "       [--native=parser::is_rust_whitespace|core-char [--adapter-cache=PRIVATE_DIR]]\n" ++
    "       Library mode writes a byte per Unicode scalar in ascending order.\n";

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
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const bin = std.fs.path.dirname(exe) orelse return error.MissingBin;
    const shim = try std.fs.path.resolve(arena, &.{ bin, "..", "lib", "libzrust_shim.dylib" });
    const backend = try std.fmt.allocPrint(arena, "-Zcodegen-backend={s}", .{shim});
    if (args.len > 1 and init.environ_map.get("ZRUST_MIR_IDENTITY") != null and
        std.mem.eql(u8, init.environ_map.get("RUSTC_WORKSPACE_WRAPPER") orelse "", exe))
        return checked.wrapper(init, args[1..], backend);
    var mir_cache: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var manifest: ?[]const u8 = null;
    var package: ?[]const u8 = null;
    var root: ?[]const u8 = null;
    var native: ?[]const u8 = null;
    var adapter_cache: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--trace")) {
            options.trace = true;
        } else if (std.mem.eql(u8, arg, "--no-jit")) {
            options.jit = false;
        } else if (cli.namedValue(arg, "--manifest-path")) |v| {
            if (manifest != null or v.len == 0) return error.Usage;
            manifest = arg;
        } else if (cli.namedValue(arg, "--package")) |v| {
            if (package != null or v.len == 0) return error.Usage;
            package = arg;
        } else if (cli.namedValue(arg, "--root")) |v| {
            if (root != null or v.len == 0) return error.Usage;
            root = v;
        } else if (cli.namedValue(arg, "--native")) |v| {
            if (native != null) return error.Usage;
            native = v;
        } else if (cli.namedValue(arg, "--mir-cache")) |v| {
            if (mir_cache != null or v.len == 0) return error.Usage;
            mir_cache = v;
        } else if (cli.namedValue(arg, "--adapter-cache")) |v| {
            if (adapter_cache != null or v.len == 0) return error.Usage;
            adapter_cache = v;
        } else if (cli.namedValue(arg, "--threshold")) |v| {
            options.threshold = std.fmt.parseInt(u64, v, 10) catch return error.Usage;
            if (options.threshold == 0) return error.Usage;
        } else if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return 0;
        } else if (file == null and std.mem.endsWith(u8, arg, ".rs")) {
            // An absolute path cannot be mistaken for a rustc flag or response file.
            file = try std.Io.Dir.cwd().realPathFileAlloc(init.io, arg, arena);
        } else return error.Usage;
    }
    if (adapter_cache != null and native == null) return error.Usage;
    if (mir_cache != null and file != null) return error.Usage;
    var session: ?checked.Session = null;
    defer if (session) |c| c.store.close(init.io);
    var env = try init.environ_map.clone(arena);
    try env.put("ZRUST_ZRMIR_ONLY", "1");
    try env.put("ZRUST_RUN_MIR", "1");
    try env.put("ZRUST_CODEGEN", "/dev/null");
    _ = env.swapRemove("ZRUST_MIR_ROOT");
    _ = env.swapRemove("ZRUST_MIR_NATIVE");
    const flags: []const []const u8 = &.{
        backend,
        "-Copt-level=0",
        "-Cdebug-assertions=yes",
        "-Coverflow-checks=no",
        "-Cpanic=abort",
        "-Ccodegen-units=1",
        "-Clinker=/dev/null",
    };
    const mode = if (native) |v| try imports.Mode.parse(v) else null;
    var rustc = try driver.pinnedRustc(init, arena);
    if ((native != null or mir_cache != null) and rustc.len == 1 and !std.fs.path.isAbsolute(rustc[0]) and std.mem.indexOfScalar(u8, rustc[0], '/') != null) {
        const path = try std.Io.Dir.cwd().realPathFileAlloc(init.io, rustc[0], arena);
        rustc = try arena.dupe([]const u8, &.{path});
    }
    const argv = if (file) |source| blk: {
        if (manifest != null or package != null or root != null or native != null) return error.Usage;
        break :blk try std.mem.concat(arena, []const u8, &.{
            rustc, flags, &.{ "--edition=2024", "--target=" ++ target, "--crate-type=bin", "-Funsafe-code", source },
        });
    } else blk: {
        const path_arg = manifest orelse return error.Usage;
        try env.put("ZRUST_MIR_ROOT", root orelse return error.Usage);
        if (native) |v| try env.put("ZRUST_MIR_NATIVE", v);
        // Cargo prepares host tools and dependencies normally. Only the selected
        // library gets the backend flags. Keep dump-only builds out of normal targets.
        const dir = try std.fs.path.join(arena, &.{ env.get("CARGO_TARGET_DIR") orelse "target", "zrust-mir" });
        try env.put("CARGO_TARGET_DIR", dir);
        try env.put("CARGO_BUILD_BUILD_DIR", dir);
        try env.put("CARGO_INCREMENTAL", "0");
        const by_content = adapter_cache != null or mir_cache != null;
        if (by_content) try env.put("CARGO_BUILD_FINGERPRINT", "content");
        // Before the session fingerprints the request, which RUSTC is part of.
        if (rustc.len == 1) try env.put("RUSTC", rustc[0]) else _ = env.swapRemove("RUSTC");
        if (mir_cache) |path| session = try checked.Session.start(init, .{ .path = path, .env = init.environ_map, .shim = shim }, rustc, &env);
        break :blk try std.mem.concat(arena, []const u8, &.{
            &.{ "rustup", "run", toolchain, "cargo", "rustc", "--offline", "--locked", "--lib", "--target=" ++ target, path_arg, package orelse return error.Usage },
            // A same-size edit can preserve mtime. Get current Cargo inputs even in that case.
            if (by_content) &.{"-Zchecksum-freshness"} else &.{},
            if (options.trace) &.{"--timings"} else &.{},
            if (native != null) &.{"--message-format=json-render-diagnostics"} else &.{},
            &.{ "--", "-Zinline-mir=no" },
            flags,
        });
    };
    const child = try std.process.run(arena, init.io, .{ .argv = argv, .environ_map = &env });
    if (child.stderr.len != 0) std.debug.print("{s}", .{child.stderr});
    if (child.term != .exited) return error.FrontendTerminated;
    if (child.term.exited != 0) return child.term.exited;

    // Private shim envelope. The unit itself still uses the checked binary ZRMIR codec.
    const messages = if (session) |*c| try c.collect(arena, child.stdout) else child.stdout;
    var bindings: imports.Bindings = .{
        .messages = messages,
        .rustc = rustc,
        .cache = if (adapter_cache) |path| .{ .path = path, .env = init.environ_map, .shim = shim, .installation = if (session) |c| c.installation else null } else null,
    };
    const dump = if (root != null) blk: {
        if (!std.mem.endsWith(u8, messages, "\n")) return error.MissingMir;
        const line = if (mode) |m| try bindings.parse(arena, m) else messages[0 .. messages.len - 1];
        break :blk try cargoDump(arena, line);
    } else child.stdout;
    const header = @sizeOf(u128) + @sizeOf(u32);
    if (dump.len <= header or !zrmir.binary.isBinary(dump[header..])) return error.MissingMir;
    const export_ns = std.mem.readInt(u128, dump[0..16], .little);
    const symbol = std.mem.readInt(u32, dump[16..header], .little);
    const frontend_done = std.Io.Timestamp.now(init.io, .awake);
    if (options.trace and session == null) {
        const rss = vm.peakRss(std.c.rusage.CHILDREN);
        options.event("frontend_done", " export_ns={d} rustc_rss={d}", .{ export_ns, rss });
    }
    const module = try zrmir.load(arena, dump[header..], diag);
    if (!std.mem.eql(u8, module.target.triple, target) or module.target.endian != .little or
        module.target.pointer_width != 64 or module.opt_level != .none or module.overflow_checks or
        module.panic_strategy != .abort) return error.UnexpectedProfile;
    const entry: vm.Entry = if (root != null) .{ .predicate = symbol } else .{ .binary_exit = symbol };
    const imports_ptr = if (native != null) &bindings else null;
    const program = try @import("mir/program.zig").prepare(arena, &module, entry, diag, imports_ptr);
    if (session) |c| {
        const store_ns = try c.publish(init.io);
        if (options.trace) options.eventAt(frontend_done, "frontend_done", " export_ns={d} rustc_rss={d} mir_hit={d} mir_stored={d} root_analyses={d} mir_lookup_ns={d} mir_store_ns={d}", .{
            if (c.hit) 0 else export_ns, vm.peakRss(std.c.rusage.CHILDREN), @intFromBool(c.hit), @intFromBool(c.manifest.len != 0), @intFromBool(!c.hit), c.lookup_ns, store_ns,
        });
    }
    return vm.execute(arena, &module, entry, program, options, diag, imports_ptr);
}

// Cargo treats compiler stdout as text. Require one fresh, intact envelope,
// including on a repeated launch where Cargo might consider a unit fresh.
fn cargoDump(arena: std.mem.Allocator, stdout: []const u8) ![]const u8 {
    const prefix = "zrust-mir ";
    if (!std.mem.startsWith(u8, stdout, prefix)) return error.MissingMir;
    const hex = stdout[prefix.len..];
    return try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex);
}

test {
    _ = checked;
}
