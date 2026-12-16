//! Keep Cargo's host tools on the system linker and its native dev artifacts
//! separate from sessions that could contain LLVM objects.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const cargo_set = @import("cargo_set.zig");
const options = @import("build_options");
const eql = std.mem.eql;
const target = "aarch64-apple-darwin";
const mode = "ZRUST_CARGO_JIT";
/// How many threads rustc's own frontend gets in each native dev unit. Unset, the driver chooses.
const frontend_jobs_env = "ZRUST_FRONTEND_JOBS";
/// For a unit compiled from nothing. More gained nothing on 16 cores (docs/perf/t47/results.md).
const cold_frontend_jobs = "8";
/// With a session to reuse little work is left to share, and the threads cost more than they save.
const warm_frontend_jobs = "1";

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

/// The most Cargo says about one build in JSON.
const messages_limit = 1 << 30;

/// Builds as `zrust cargo build` would and keeps the units of the dependencies as a set (`cargo_set.zig`).
fn prepare(init: std.process.Init, argv: []const []const u8, env: *std.process.Environ.Map, dir: []const u8, args: []const []const u8, external: bool) !u8 {
    const arena = init.arena.allocator();
    const json: []const []const u8 = &.{"--message-format=json-render-diagnostics"};
    var child = std.process.spawn(init.io, .{
        .argv = try std.mem.concat(arena, []const u8, &.{ argv, json }),
        .environ_map = env,
        .stdout = .pipe,
    }) catch |err| {
        std.debug.print("zrust: cannot run Cargo: {s}\n", .{@errorName(err)});
        return 2;
    };
    var buffer: [64 * 1024]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(init.io, &buffer);
    const messages = try reader.interface.allocRemaining(arena, .limited(messages_limit));
    switch (try child.wait(init.io)) {
        .exited => |code| if (code != 0) return code,
        else => return 1,
    }
    return cargo_set.save(arena, init.io, env, dir, args, messages, external);
}

pub fn run(init: std.process.Init, supplied: []const []const u8) !u8 {
    const preparing = supplied.len != 0 and eql(u8, supplied[0], "prepare");
    const external = preparing and supplied.len > 1 and eql(u8, supplied[1], "--external");
    const args = if (preparing)
        try std.mem.concat(init.arena.allocator(), []const u8, &.{ &.{"build"}, supplied[if (external) 2 else 1..] })
    else
        supplied;
    const release = optimized(args) orelse {
        std.debug.print("usage: zrust cargo <build|run|test|bench|prepare [--external]> [--release] [Cargo arguments] (standard profiles only)\n", .{});
        return 2;
    };
    if (preparing and release) {
        std.debug.print("zrust cargo prepare keeps native dev units only\n", .{});
        return 2;
    }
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
    var native_dir: ?[]const u8 = null;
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
        native_dir = dir;
        try env.put("CARGO_TARGET_DIR", dir);
        try env.put("CARGO_BUILD_BUILD_DIR", dir);
        try env.put(mode, "1");
        if (env.get("ZRUST_INCREMENTAL") == null) try env.put("ZRUST_INCREMENTAL", "always");
        // A new checkout has new modification times: what the sources hold decides whether a unit is fresh.
        try env.put("CARGO_UNSTABLE_CHECKSUM_FRESHNESS", "true");
        try env.put("CARGO_BUILD_FINGERPRINT", "content");
        extra = &.{"--target=" ++ target};
    }
    const argv = try std.mem.concat(arena, []const u8, &.{
        &.{ "rustup", "run", options.rust_toolchain, "cargo", args[0] }, extra, args[1..],
    });
    if (native_dir) |dir| {
        if (preparing) return prepare(init, argv, &env, dir, args[1..], external);
        // A set only saves time. Whatever goes wrong with one leaves a build without it.
        cargo_set.install(arena, init.io, &env, dir, args[1..]) catch |err| {
            std.debug.print("zrust: no prepared Cargo set: {s}\n", .{@errorName(err)});
        };
    }
    const err = std.process.replace(init.io, .{ .argv = argv, .environ_map = &env });
    std.debug.print("zrust: cannot run Cargo: {s}\n", .{@errorName(err)});
    return 2;
}

pub fn targetArgs(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, bin: []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    if (!eql(u8, env.get(mode) orelse "", "1") or !eql(u8, env.get("ZRUST_DEV_UNIT") orelse "", "1")) return args;
    // With an explicit Cargo target, build scripts and proc macros have no
    // --target. Keep their native executables and dynamic libraries intact.
    var native = false;
    var executable = false;
    var crate: []const u8 = "";
    var incremental: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) {
        const option = cli.optionAt(args, i) orelse {
            if (eql(u8, args[i], "--test")) executable = true;
            i += 1;
            continue;
        };
        if (option.name == .target) native = eql(u8, option.value, target);
        if (option.name == .crate_type and eql(u8, option.value, "bin")) executable = true;
        if (option.name == .crate_name) crate = option.value;
        if (option.name == .codegen) incremental = cli.namedValue(option.value, "incremental") orelse incremental;
        i += option.args;
    }
    if (!native) return args;
    const link: []const []const u8 = if (executable)
        &.{try std.fmt.allocPrint(arena, "-Clinker={s}/zrust-jit-ld", .{bin})}
    else
        &.{};
    // Only here and not in Cargo's flags: the number of threads is no input of what a unit compiles to.
    const warm = if (incremental) |dir| hasSession(io, dir, crate) else false;
    const jobs: []const []const u8 = &.{
        "-Zunstable-options",
        try std.fmt.allocPrint(arena, "--jobs-frontend={s}", .{env.get(frontend_jobs_env) orelse if (warm) warm_frontend_jobs else cold_frontend_jobs}),
    };
    return std.mem.concat(arena, []const u8, &.{ args, &.{"-Cprefer-dynamic"}, link, jobs });
}

/// Whether the directory of `-C incremental` has a session of a crate of this name. rustc names the session's directory
/// after the crate and a hash the driver cannot know, so a program counts as warm once its library of the same name is.
fn hasSession(io: std.Io, incremental: []const u8, crate: []const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, incremental, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind == .directory and entry.name.len > crate.len and std.mem.startsWith(u8, entry.name, crate) and entry.name[crate.len] == '-') return true;
    }
    return false;
}

test "Cargo arguments stop at the program boundary" {
    try std.testing.expectEqual(false, optimized(&.{ "run", "--", "--release" }).?);
    try std.testing.expectEqual(true, optimized(&.{ "test", "-r" }).?);
    try std.testing.expectEqual(true, optimized(&.{"bench"}).?);
    try std.testing.expect(optimized(&.{ "build", "--profile=other" }) == null);
}
