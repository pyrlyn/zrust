//! Keep Cargo's host tools on the system linker and its native dev artifacts
//! separate from sessions that could contain LLVM objects.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const options = @import("build_options");
const eql = std.mem.eql;
const target = "aarch64-apple-darwin";
const mode = "ZRUST_CARGO_JIT";

fn optimized(args: []const []const u8) ?bool {
    if (args.len == 0) return null;
    const bench = eql(u8, args[0], "bench");
    if (!bench and !eql(u8, args[0], "build") and !eql(u8, args[0], "run") and !eql(u8, args[0], "test")) return null;
    var release = bench;
    for (args[1..]) |arg| {
        if (eql(u8, arg, "--")) break;
        if (eql(u8, arg, "--release") or eql(u8, arg, "-r")) release = true;
        if (eql(u8, arg, "--profile") or cli.namedValue(arg, "--profile") != null) return null;
    }
    return release;
}

// Cargo can decide that an entire crate is fresh without running rustc. Give
// each native installation its own graph, including the host dependencies.
// A launcher embeds paths, so an identical installation elsewhere must miss.
fn namespace(init: std.process.Init, bin: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    var hash = cache.Hasher.init();
    hash.toolchain(options.rust_toolchain);
    hash.target(target);
    hash.codegen("zjit-debug");
    for ([_][]const u8{ "zrust-rustc", "zrust-codegen", "zrust-jit", "zrust-jit-ld", "../lib/libzrust_shim.dylib" }) |file| {
        const path = try std.fs.path.resolve(arena, &.{ bin, file });
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited);
        hash.external(path, cache.contentsHash(bytes));
    }
    const key = hash.final();
    const root = init.environ_map.get("CARGO_TARGET_DIR") orelse "target";
    return std.fs.path.join(arena, &.{ root, try std.fmt.allocPrint(arena, "zrust-{x}", .{key[0..16]}) });
}

pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    const release = optimized(args) orelse {
        std.debug.print("usage: zrust cargo <build|run|test|bench> [--release] [Cargo arguments] (standard profiles only)\n", .{});
        return 2;
    };
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) {
        std.debug.print("zrust cargo requires the Apple Silicon native runner\n", .{});
        return 2;
    }
    const arena = init.arena.allocator();
    const bin = std.fs.path.dirname(try std.process.executablePathAlloc(init.io, arena)) orelse ".";
    var env = try init.environ_map.clone(arena);
    try env.put("RUSTC", try std.fs.path.join(arena, &.{ bin, "zrust-rustc" }));
    try env.put("ZRUST_BACKEND", if (release) "llvm" else "zjit-debug");
    _ = env.swapRemove(mode);
    var extra: []const []const u8 = &.{};
    if (!release) {
        for (args[1..]) |arg| {
            if (eql(u8, arg, "--")) break;
            for ([_][]const u8{ "--target-dir", "--target", "--build-dir" }) |flag| {
                if (eql(u8, arg, flag) or cli.namedValue(arg, flag) != null) {
                    std.debug.print("zrust cargo selects the native target and output directories. Set CARGO_TARGET_DIR for the parent.\n", .{});
                    return 2;
                }
            }
        }
        const dir = try namespace(init, bin);
        try env.put("CARGO_TARGET_DIR", dir);
        try env.put("CARGO_BUILD_BUILD_DIR", dir);
        try env.put(mode, "1");
        if (env.get("ZRUST_INCREMENTAL") == null) try env.put("ZRUST_INCREMENTAL", "always");
        extra = &.{"--target=" ++ target};
    }
    const argv = try std.mem.concat(arena, []const u8, &.{
        &.{ "rustup", "run", options.rust_toolchain, "cargo", args[0] }, extra, args[1..],
    });
    const err = std.process.replace(init.io, .{ .argv = argv, .environ_map = &env });
    std.debug.print("zrust: cannot run Cargo: {s}\n", .{@errorName(err)});
    return 2;
}

pub fn targetArgs(arena: std.mem.Allocator, args: []const []const u8, bin: []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    if (!eql(u8, env.get(mode) orelse "", "1") or !eql(u8, env.get("ZRUST_DEV_UNIT") orelse "", "1")) return args;
    // With an explicit Cargo target, build scripts and proc macros have no
    // --target. Keep their native executables and dynamic libraries intact.
    var native = false;
    var executable = false;
    var i: usize = 0;
    while (i < args.len) {
        const option = cli.optionAt(args, i) orelse {
            if (eql(u8, args[i], "--test")) executable = true;
            i += 1;
            continue;
        };
        if (option.name == .target) native = eql(u8, option.value, target);
        if (option.name == .crate_type and eql(u8, option.value, "bin")) executable = true;
        i += option.args;
    }
    if (!native) return args;
    const link: []const []const u8 = if (executable)
        &.{try std.fmt.allocPrint(arena, "-Clinker={s}/zrust-jit-ld", .{bin})}
    else
        &.{};
    return std.mem.concat(arena, []const u8, &.{ args, &.{"-Cprefer-dynamic"}, link });
}

test "Cargo arguments stop at the program boundary" {
    try std.testing.expectEqual(false, optimized(&.{ "run", "--", "--release" }).?);
    try std.testing.expectEqual(true, optimized(&.{ "test", "-r" }).?);
    try std.testing.expectEqual(true, optimized(&.{"bench"}).?);
    try std.testing.expect(optimized(&.{ "build", "--profile=other" }) == null);
}
