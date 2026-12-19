//! Keep Cargo's host tools on the system linker and its native dev artifacts
//! separate from sessions that could contain LLVM objects.
const std = @import("std");
const builtin = @import("builtin");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const cargo_set = @import("cargo_set.zig");
const options = @import("build_options");
const eql = std.mem.eql;
pub const target = "aarch64-apple-darwin";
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
    if (binUnits(init.environ_map)) hash.flag("bin-units-16");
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

const Unit = struct { executable: bool = false, crate: []const u8 = "", incremental: ?[]const u8 = null, threads: bool = false };

/// The native dev unit of a `zrust cargo` build that `args` compile, or null for any other compilation.
fn nativeDevUnit(args: []const []const u8, env: *const std.process.Environ.Map) ?Unit {
    if (!eql(u8, env.get(mode) orelse "", "1") or !eql(u8, env.get("ZRUST_DEV_UNIT") orelse "", "1")) return null;
    // With an explicit Cargo target, build scripts and proc macros have no
    // --target. Keep their native executables and dynamic libraries intact.
    var native = false;
    var unit: Unit = .{};
    var i: usize = 0;
    while (i < args.len) {
        const option = cli.optionAt(args, i) orelse {
            if (eql(u8, args[i], "--test")) unit.executable = true;
            if (std.mem.startsWith(u8, args[i], "--jobs-frontend")) unit.threads = true;
            i += 1;
            continue;
        };
        if (option.name == .target) native = eql(u8, option.value, target);
        if (option.name == .crate_type and eql(u8, option.value, "bin")) unit.executable = true;
        if (option.name == .crate_name) unit.crate = option.value;
        if (option.name == .codegen) unit.incremental = cli.namedValue(option.value, "incremental") orelse unit.incremental;
        if (option.name == .unstable and cli.namedValue(option.value, "threads") != null) unit.threads = true;
        i += option.args;
    }
    return if (native) unit else null;
}

pub fn jitLinker(arena: std.mem.Allocator, bin: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "-Clinker={s}/zrust-jit-ld", .{bin});
}

fn binUnits(env: *const std.process.Environ.Map) bool {
    return eql(u8, env.get("ZRUST_TRY_BIN_UNITS") orelse "", "1");
}

// The launcher retains a file per CGU. Respect explicit layout choices and
// leave tests, libraries and response files outside the experiment.
fn eligibleBinary(args: []const []const u8) bool {
    var binary = false;
    for (args, 0..) |arg, i| {
        if (cli.isResponseFile(arg) or eql(u8, arg, "--test")) return false;
        const opt = cli.optionAt(args, i) orelse continue;
        if (opt.name == .crate_type) {
            if (!eql(u8, opt.value, "bin")) return false;
            binary = true;
        }
        if (opt.name == .codegen and (cli.namedValue(opt.value, "codegen-units") != null or
            cli.namedValue(opt.value, "codegen_units") != null)) return false;
    }
    return binary;
}

test "a launcher can use fewer units only for a binary without an explicit setting" {
    try std.testing.expect(eligibleBinary(&.{ "--crate-type", "bin" }));
    const excluded = [_][]const []const u8{
        &.{"--crate-type=lib"},
        &.{ "--crate-type=bin", "-Ccodegen-units=1" },
        &.{ "--crate-type=bin", "--codegen", "codegen_units=2" },
        &.{ "--crate-type=bin", "@args" },
        &.{ "--crate-type=bin", "--test" },
    };
    for (excluded) |args| try std.testing.expect(!eligibleBinary(args));
}

pub fn targetArgs(arena: std.mem.Allocator, args: []const []const u8, bin: []const u8, env: *std.process.Environ.Map) ![]const []const u8 {
    const unit = nativeDevUnit(args, env) orelse return args;
    const link: []const []const u8 = if (unit.executable)
        &.{try jitLinker(arena, bin)}
    else
        &.{};
    const units: []const []const u8 = if (unit.executable and unit.incremental != null and binUnits(env) and eligibleBinary(args))
        &.{"-Ccodegen-units=16"}
    else
        &.{};
    return std.mem.concat(arena, []const u8, &.{ args, &.{"-Cprefer-dynamic"}, link, units });
}

test "a launcher gets sixteen units only when the experiment is asked for exactly" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put(mode, "1");
    try env.put("ZRUST_DEV_UNIT", "1");
    const args = [_][]const u8{ "--crate-name", "app", "--crate-type", "bin", "--target", target, "-Cincremental=/inc" };
    for ([_][]const u8{ "", "0", "yes" }) |value| {
        if (value.len > 0) try env.put("ZRUST_TRY_BIN_UNITS", value);
        const given = try targetArgs(arena, &args, "/bin", &env);
        try std.testing.expectEqualStrings("-Clinker=/bin/zrust-jit-ld", given[given.len - 1]);
        try std.testing.expectEqual(args.len + 2, given.len);
    }
    try env.put("ZRUST_TRY_BIN_UNITS", "1");
    const given = try targetArgs(arena, &args, "/bin", &env);
    try std.testing.expectEqualStrings("-Ccodegen-units=16", given[given.len - 1]);
    // Not for a binary without incremental data (a dependency's program, a release build).
    const fresh = try targetArgs(arena, args[0..6], "/bin", &env);
    try std.testing.expectEqualStrings("-Clinker=/bin/zrust-jit-ld", fresh[fresh.len - 1]);
}

/// The threads of rustc's own frontend, for `args` as rustc will get them. Passed here and not in Cargo's flags: their
/// number is no input of what a unit compiles to. `recorded` is the crate's size file (`incremental.zig`), if it has one.
pub fn frontendArgs(arena: std.mem.Allocator, io: std.Io, args: []const []const u8, env: *const std.process.Environ.Map, recorded: ?[]const u8) ![]const []const u8 {
    const unit = nativeDevUnit(args, env) orelse return &.{};
    // rustc refuses the number given twice, and `trybuild` passes `-Zthreads=1` with every test it compiles.
    if (unit.threads) return &.{};
    const chosen = env.get(frontend_jobs_env) orelse "";
    // Cargo can already have a full wave of registry libraries in flight. Limit nested
    // parallelism on non-incremental units, leaving incremental workspace libraries alone.
    const limited = unit.incremental == null and !unit.executable and
        eql(u8, env.get("ZRUST_TRY_DEP_JOBS") orelse "", "1");
    const jobs = if (chosen.len > 0)
        chosen
    else if (limited)
        "2"
    else if (isCompiledBefore(io, unit, recorded))
        warm_frontend_jobs
    else
        cold_frontend_jobs;
    return arena.dupe([]const u8, &.{ "-Zunstable-options", try std.fmt.allocPrint(arena, "--jobs-frontend={s}", .{jobs}) });
}

/// Whether rustc has a session of the unit to reuse. The session's directory is named after the crate and a hash the
/// driver cannot know, and other units have the same name: the crate with other features, or its program. The size file
/// is named after the unit itself.
fn isCompiledBefore(io: std.Io, unit: Unit, recorded: ?[]const u8) bool {
    var dir = std.Io.Dir.cwd().openDir(io, unit.incremental orelse return false, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    if (recorded) |path| std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind == .directory and entry.name.len > unit.crate.len and std.mem.startsWith(u8, entry.name, unit.crate) and entry.name[unit.crate.len] == '-') return true;
    }
    return false;
}

test "only native dev units get frontend threads, and fewer once they were compiled" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var env: std.process.Environ.Map = .init(arena);
    const incremental = try std.fmt.allocPrint(arena, "-Cincremental={s}", .{dir});
    const args = [_][]const u8{ "--crate-name", "app", "--target", target, incremental };
    const size = try std.fs.path.join(arena, &.{ dir, "app-1" });

    try std.testing.expectEqual(0, (try frontendArgs(arena, io, &args, &env, null)).len);
    try env.put(mode, "1");
    try env.put("ZRUST_DEV_UNIT", "1");
    try std.testing.expectEqual(0, (try frontendArgs(arena, io, &.{ "--crate-name", "build_script_build" }, &env, null)).len);
    try std.testing.expectEqualStrings("--jobs-frontend=8", (try frontendArgs(arena, io, &args, &env, size))[1]);
    // The dependency-thread experiment is off unless asked for exactly.
    for ([_][]const u8{ "", "0", "yes" }) |value| {
        if (value.len > 0) try env.put("ZRUST_TRY_DEP_JOBS", value);
        try std.testing.expectEqualStrings("--jobs-frontend=8", (try frontendArgs(arena, io, args[0..4], &env, null))[1]);
    }
    try env.put("ZRUST_TRY_DEP_JOBS", "1");
    try std.testing.expectEqualStrings("--jobs-frontend=2", (try frontendArgs(arena, io, args[0..4], &env, null))[1]);
    try std.testing.expectEqualStrings("--jobs-frontend=8", (try frontendArgs(arena, io, &args, &env, size))[1]);
    // The session of a library of the same name, then the crate's own record.
    try tmp.dir.createDir(io, "app-0abc", .default_dir);
    try std.testing.expectEqualStrings("--jobs-frontend=8", (try frontendArgs(arena, io, &args, &env, size))[1]);
    try tmp.dir.writeFile(io, .{ .sub_path = "app-1", .data = "1\n" });
    try std.testing.expectEqualStrings("--jobs-frontend=1", (try frontendArgs(arena, io, &args, &env, size))[1]);
    try env.put(frontend_jobs_env, "3");
    try std.testing.expectEqualStrings("--jobs-frontend=3", (try frontendArgs(arena, io, &args, &env, size))[1]);
    for ([_][]const []const u8{ &.{"-Zthreads=1"}, &.{ "-Z", "threads=1" }, &.{"--jobs-frontend=2"}, &.{ "--jobs-frontend", "2" } }) |own| {
        const given = try std.mem.concat(arena, []const u8, &.{ &args, own });
        try std.testing.expectEqual(0, (try frontendArgs(arena, io, given, &env, size)).len);
    }
}

test "Cargo arguments stop at the program boundary" {
    try std.testing.expectEqual(false, optimized(&.{ "run", "--", "--release" }).?);
    try std.testing.expectEqual(true, optimized(&.{ "test", "-r" }).?);
    try std.testing.expectEqual(true, optimized(&.{"bench"}).?);
    try std.testing.expect(optimized(&.{ "build", "--profile=other" }) == null);
}
