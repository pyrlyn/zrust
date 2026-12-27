const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const executable_exports = @import("executable_exports.zig");
const incremental = @import("incremental.zig");

const cache = @import("frontend_cache.zig");
const cargo = @import("cargo.zig");
const cli = @import("rustc_args.zig");
const crate_cache = @import("crate_cache.zig");
const workspace_path = @import("workspace_path.zig");

const usage =
    \\usage: zrust rustc <rustc arguments>
    \\       zrust build <file.rs> [-O] [-o <output>] [rustc arguments]
    \\       zrust dump-zrmir <file.rs> [rustc arguments]
    \\       zrust cargo <build|run|test|bench> [Cargo arguments] (Apple Silicon)
    \\       zrust cargo prepare [--external] [cargo build arguments]
    \\       zrust --version
    \\
    \\  rustc        run the pinned rustc with zrust as its code generator
    \\  build        the same, writing into `target/` unless told where to
    \\  dump-zrmir   write the ZRMIR of every codegen unit instead of compiling, and print the paths
    \\  cargo prepare  build, then keep the dependencies for empty target directories (docs/CARGO_SETS.md);
    \\               --external keeps no crate of the workspace
    \\
    \\Installed as `zrust-rustc`, the program is `zrust rustc`: Cargo's RUSTC.
    \\
    \\  --zrust-compact-tests  run strict Cargo dev tests from their objects on Apple Silicon
    \\  --zrust-test-dylib=<path>  share libtest in strict Cargo dev tests (absolute path)
    \\
    \\Environment:
    \\  ZRUST_RUSTC=<path>   the rustc of the pinned nightly to run, instead of the one found when zrust was built
    \\  ZRUST_BACKEND=zjit-debug   strict dev/test, LLVM release/bench
    \\  ZRUST_CARGO_PROFILE        custom profile mapping, e.g. quick=dev or ship=release
    \\  ZRUST_CARGO_SETS=<dir>     where `cargo prepare` keeps its sets and `cargo build` looks for one
    \\  ZRUST_INCREMENTAL    which crates `-C incremental` holds for: auto (the default: those large enough to gain
    \\                       from it), always (all, as the command line says) or never
    \\  ZRUST_RELOCATE_WORKSPACE  remap the workspace root to `.` so another checkout hits the caches (on when a
    \\                       cache is set; `1` forces it, `0`/`off` leaves real paths)
    \\  ZRUST_CRATE_CACHE=<dir>  keep rustc outputs keyed by remapped sources and flags, and restore them in another
    \\                       checkout. Unset leaves the cache off
    \\  ZRUST_FRONTEND_JOBS=<n>  `--jobs-frontend` for every rustc the driver starts (unset: Apple Silicon cargo only)
    \\  ZRUST_MIR_CHECK_AFTER_METADATA  0/off/false: borrow-check every body of a debug rlib before its metadata
    \\                       (unset: after the metadata, at codegen)
    \\  ZRUST_OBJECT_CACHE=<dir>  keep object files keyed by ZRMIR (docs/ZRMIR.md)
    \\
;

/// The name under which the program behaves as `zrust rustc`, for Cargo's `RUSTC`, which takes no arguments.
const rustc_name = "zrust-rustc";

/// Names the rustc to run instead of the one `zig build` found for the pinned nightly.
const rustc_env = "ZRUST_RUSTC";

/// Where `build` puts its output when the command line names no place.
const default_out_dir = "target";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var buffer: [1024]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout.interface;

    // Cargo runs `RUSTC` itself, with rustc's arguments: the name says which command it is.
    if (std.mem.eql(u8, std.fs.path.stem(std.fs.path.basename(args[0])), rustc_name)) {
        return runRustc(init, args[1..], .{ .replace = true });
    }

    if (args.len < 2) {
        std.debug.print("{s}", .{usage});
        return 2;
    }
    const command = args[1];
    const rest = args[2..];

    if (std.mem.eql(u8, command, "--version")) {
        try out.print("zrust {s}\n", .{build_options.version});
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, command, "--help")) {
        try out.writeAll(usage);
        try out.flush();
        return 0;
    }
    if (std.mem.eql(u8, command, "cargo")) return cargo.run(init, rest);
    if (std.mem.eql(u8, command, "rustc")) {
        return runRustc(init, rest, .{ .replace = true });
    }
    if (std.mem.eql(u8, command, "build")) {
        if (namesOutput(rest)) return runRustc(init, rest, .{ .replace = true });
        return runRustc(init, try std.mem.concat(arena, []const u8, &.{ rest, &.{ "--out-dir", default_out_dir } }), .{ .replace = true });
    }
    if (std.mem.eql(u8, command, "dump-zrmir")) {
        return dumpZrmir(init, rest, out);
    }

    std.debug.print("zrust: unknown command `{s}`\n{s}", .{ command, usage });
    return 2;
}

fn namesOutput(rustc_args: []const []const u8) bool {
    for (rustc_args) |arg| {
        if (std.mem.startsWith(u8, arg, "-o") or std.mem.startsWith(u8, arg, "--out-dir")) return true;
    }
    return false;
}

const RustcOptions = struct {
    zrmir_only: bool = false,
    /// Become rustc rather than wait for it, when nothing is left to do afterwards: no process stays in between, and
    /// rustc's exit status and signals are the caller's directly.
    replace: bool = false,
};

// Cargo's profile directory is shared by the graph, even for optimized dev
// dependencies and unoptimized host tools in a release build.
fn cargoProfile(dir: []const u8) ?[]const u8 {
    const parent = std.fs.path.dirname(dir) orelse return null;
    const leaf = std.fs.path.basename(dir);
    // Build scripts such as proc-macro2 run rustc in subdirectories of
    // <profile>/build/<package>/<hash>/out. Even a metadata-only probe
    // changes the features the dependency enables.
    var cursor = dir;
    while (std.fs.path.dirname(cursor)) |hash| : (cursor = hash) {
        const component = std.fs.path.basename(cursor);
        if (std.mem.eql(u8, component, "..")) return null;
        if (!std.mem.eql(u8, component, "out")) continue;
        const package = std.fs.path.dirname(hash) orelse break;
        const build = std.fs.path.dirname(package) orelse break;
        if (!std.mem.eql(u8, std.fs.path.basename(build), "build")) continue;
        return std.fs.path.basename(std.fs.path.dirname(build) orelse return null);
    }
    if (std.mem.eql(u8, leaf, "deps") or std.mem.eql(u8, leaf, "examples"))
        return std.fs.path.basename(parent);
    if (std.mem.eql(u8, std.fs.path.basename(parent), "build"))
        return std.fs.path.basename(std.fs.path.dirname(parent) orelse return null);
    return null;
}

test "build script probes inherit the profile of their Cargo unit" {
    try std.testing.expectEqualStrings("debug", cargoProfile("target/debug/build/pkg/abc/out/probe").?);
    try std.testing.expectEqualStrings("release", cargoProfile("target/release/build/pkg/abc/out/nested/deps").?);
    try std.testing.expectEqualStrings("quick", cargoProfile("target/quick/build/pkg/abc/out").?);
    try std.testing.expect(cargoProfile("target/debug/out/probe") == null);
    try std.testing.expect(cargoProfile("target/debug/build/pkg/abc/out/../probe") == null);
}

fn selectProfile(args: []const []const u8, env: *std.process.Environ.Map) !bool {
    if (!std.mem.eql(u8, env.get("ZRUST_BACKEND") orelse "", "zjit-debug")) return true;
    _ = env.swapRemove("ZRUST_DEV_UNIT");
    if (env.get("CARGO_PKG_NAME") == null) return true;
    var dir: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) {
        const option = cli.optionAt(args, index) orelse {
            index += 1;
            continue;
        };
        if (option.name == .out_dir) dir = option.value;
        index += option.args;
    }
    // Cargo also queries rustc for target information without compiling a unit.
    const out = dir orelse return true;
    const profile = cargoProfile(out) orelse {
        std.debug.print("zrust: cannot determine Cargo profile from --out-dir {s}\n", .{out});
        return false;
    };
    const mode = if (std.mem.eql(u8, profile, "debug")) "dev" else if (std.mem.eql(u8, profile, "release")) "release" else cli.namedValue(env.get("ZRUST_CARGO_PROFILE") orelse "", profile) orelse "";
    if (std.mem.eql(u8, mode, "dev")) {
        try env.put("ZRUST_DEV_UNIT", "1");
    } else if (std.mem.eql(u8, mode, "release")) {
        try env.put("ZRUST_BACKEND", "llvm");
    } else {
        std.debug.print("zrust: set ZRUST_CARGO_PROFILE={s}=dev or {s}=release for this custom profile\n", .{ profile, profile });
        return false;
    }
    return true;
}

// Cargo fingerprints the choice and also forwards it to target probes and
// host tools. Only strict native dev units use the requested test layout.
const compact_flag = "--zrust-compact-tests";
fn testArgs(arena: std.mem.Allocator, args: []const []const u8, dev: bool, bin: []const u8) !?[]const []const u8 {
    var index: ?usize = null;
    var is_test = false;
    var library = false;
    var other = false;
    var native = builtin.os.tag == .macos and builtin.cpu.arch == .aarch64;
    var linker: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) {
        if (cli.optionAt(args, i)) |option| {
            switch (option.name) {
                .target => native = native and std.mem.eql(u8, option.value, cargo.target),
                .crate_type => {
                    if (std.mem.eql(u8, option.value, "lib") or std.mem.eql(u8, option.value, "rlib")) library = true else other = true;
                },
                .codegen => linker = cli.namedValue(option.value, "linker") orelse linker,
                else => {},
            }
            i += option.args;
            continue;
        }
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--")) break;
        if (std.mem.eql(u8, arg, "--test")) is_test = true;
        if (cli.namedValue(arg, "--zrust-test-dylib") != null or std.mem.eql(u8, arg, compact_flag)) {
            if (index != null) return null;
            index = i;
        }
        i += 1;
    }
    const at = index orelse return args;
    if (std.mem.eql(u8, args[at], compact_flag)) {
        var extra: []const []const u8 = &.{};
        if (dev) {
            if (!native) return null;
            if (is_test) {
                const jit = try cargo.jitLinker(arena, bin);
                if (linker) |given| {
                    if (!std.mem.eql(u8, given, jit["-Clinker=".len..])) return null;
                    extra = &.{"-Clink-arg=" ++ compact_flag};
                } else extra = &.{ jit, "-Clink-arg=" ++ compact_flag };
            } else if (library and !other) {
                // An rlib already contains each complete object with its DWARF.
                // Only the archive is referenced by downstream links.
                extra = &.{"-Csplit-debuginfo=off"};
            }
        }
        return try std.mem.concat(arena, []const u8, &.{ args[0..at], args[at + 1 ..], extra });
    }
    const path = cli.namedValue(args[at], "--zrust-test-dylib").?;
    if (!std.fs.path.isAbsolute(path)) return null;
    if (dev and is_test) {
        const result = try arena.dupe([]const u8, args);
        // force makes rustc include the dylib in its dependency format
        // calculation. Keep the synthetic crate out of the extern prelude.
        result[at] = try std.fmt.allocPrint(arena, "--extern=force,noprelude:zrust_test={s}", .{path});
        return result;
    }
    return try std.mem.concat(arena, []const u8, &.{ args[0..at], args[at + 1 ..] });
}

test "share libtest only in opted-in strict test builds" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    const flag = "--zrust-test-dylib=/test dir/libzrust_test.dylib";
    const args = &[_][]const u8{ flag, "--test", "src.rs" };
    if (builtin.os.tag != .windows) {
        const shared = (try testArgs(arena, args, true, "/bin")).?;
        try std.testing.expectEqualStrings("--extern=force,noprelude:zrust_test=/test dir/libzrust_test.dylib", shared[0]);
        try std.testing.expectEqualSlices([]const u8, args[1..], (try testArgs(arena, args, false, "/bin")).?);
        try std.testing.expectEqual(@as(usize, 0), (try testArgs(arena, args[0..1], true, "/bin")).?.len);
        try std.testing.expect(try testArgs(arena, &.{ flag, flag }, true, "/bin") == null);
    }
    try std.testing.expect(try testArgs(arena, &.{"--zrust-test-dylib=relative"}, true, "/bin") == null);
    try std.testing.expectEqualSlices([]const u8, args[1..], (try testArgs(arena, args[1..], true, "/bin")).?);
}

test "compact tests preserve release, host tools and archive debug information" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const args = &[_][]const u8{ compact_flag, "--test", "src.rs" };
    try std.testing.expectEqualSlices([]const u8, args[1..], (try testArgs(a, args, false, "/bin")).?);
    try std.testing.expect(try testArgs(a, &.{ compact_flag, compact_flag }, true, "/bin") == null);
    try std.testing.expect(try testArgs(a, &.{ compact_flag, "--zrust-test-dylib=/test" }, true, "/bin") == null);
    try std.testing.expect(try testArgs(a, &.{ compact_flag, "--target=wasm32-unknown-unknown" }, true, "/bin") == null);
    if (builtin.os.tag != .macos or builtin.cpu.arch != .aarch64) return;
    try std.testing.expect(try testArgs(a, &.{ compact_flag, "--test", "-Clinker=custom" }, true, "/bin") == null);
    const linked = (try testArgs(a, args, true, "/bin")).?;
    try std.testing.expectEqualStrings("-Clinker=/bin/zrust-jit-ld", linked[2]);
    const mac = (try testArgs(a, &.{ compact_flag, "--crate-type=proc-macro" }, true, "/bin")).?;
    try std.testing.expectEqual(@as(usize, 1), mac.len);
    const lib = (try testArgs(a, &.{ compact_flag, "--crate-type", "lib", "-Cdebuginfo=2" }, true, "/bin")).?;
    try std.testing.expectEqualStrings("-Cdebuginfo=2", lib[2]);
    try std.testing.expectEqualStrings("-Csplit-debuginfo=off", lib[3]);
}

/// Runs the pinned rustc with the shim as its backend. Returns rustc's exit code, unless rustc replaces this process.
fn runRustc(init: std.process.Init, supplied: []const []const u8, options: RustcOptions) !u8 {
    const arena = init.arena.allocator();

    // The shim and the code generator are installed next to this binary, and rustc needs both by absolute path:
    // it resolves a relative `-Zcodegen-backend` against the sysroot, and the shim runs wherever rustc was started.
    const self_path = try std.process.executablePathAlloc(init.io, arena);
    const bin_dir = std.fs.path.dirname(self_path) orelse ".";
    const host = &builtin.target;
    const shim = try std.fs.path.resolve(arena, &.{
        bin_dir,
        "..",
        "lib",
        try std.fmt.allocPrint(arena, "{s}zrust_shim{s}", .{ host.libPrefix(), host.dynamicLibSuffix() }),
    });
    const codegen = try std.fs.path.resolve(arena, &.{
        bin_dir,
        try std.fmt.allocPrint(arena, "zrust-codegen{s}", .{host.exeFileExt()}),
    });

    var environ = try init.environ_map.clone(arena);
    if (!try selectProfile(supplied, &environ)) return 2;
    const rustc_args = try cargo.targetArgs(arena, supplied, bin_dir, &environ);
    try environ.put("ZRUST_CODEGEN", codegen);
    if (options.zrmir_only) try environ.put("ZRUST_ZRMIR_ONLY", "1");

    // The pinned nightly's own rustc, not whatever `rustc` the directory or the environment selects: the shim is
    // built against that nightly's unstable compiler crates and loads into no other.
    const rustc = try pinnedRustc(init, arena);
    const dev = std.mem.eql(u8, environ.get("ZRUST_BACKEND") orelse "", "zjit-debug") and
        std.mem.eql(u8, environ.get("ZRUST_DEV_UNIT") orelse "", "1");
    const args = try testArgs(arena, rustc_args, dev, bin_dir) orelse {
        std.debug.print("zrust: use one --zrust-test-dylib=<absolute path> or --zrust-compact-tests (Apple Silicon, native test linker only)\n", .{});
        return 2;
    };
    const mode = incremental.Mode.parse(environ.get(incremental.mode_env)) orelse {
        std.debug.print("zrust: {s} is `{s}`; set it to auto, always or never\n", .{ incremental.mode_env, environ.get(incremental.mode_env).? });
        return 2;
    };
    const chosen = try chooseIncremental(init.io, arena, args, mode, &environ);
    const remapped = try withWorkspaceRemap(arena, init.io, chosen, &environ);
    const argv = try std.mem.concat(arena, []const u8, &.{
        rustc,
        &.{try std.fmt.allocPrint(arena, "-Zcodegen-backend={s}", .{shim})},
        try executable_exports.withRule(arena, remapped.args, host.os.tag.isDarwin()),
        try cargo.frontendArgs(arena, init.io, remapped.args, &environ, environ.get(incremental.size_file_env)),
    });
    const shown = try std.mem.join(arena, " ", rustc);

    const cached = CachedCrate.of(arena, init.io, remapped, &environ);
    if (cached) |crate| if (try crate.restore(init, &environ)) return 0;

    const capture = cached != null;
    if (options.replace and std.process.can_replace and !capture) {
        const err = std.process.replace(init.io, .{ .argv = argv, .environ_map = &environ });
        std.debug.print("zrust: cannot run `{s}`: {s}\n", .{ shown, @errorName(err) });
        return 2;
    }
    if (!capture) {
        var child = std.process.spawn(init.io, .{ .argv = argv, .environ_map = &environ }) catch |err| {
            std.debug.print("zrust: cannot run `{s}`: {s}\n", .{ shown, @errorName(err) });
            return 2;
        };
        return switch (try child.wait(init.io)) {
            .exited => |code| code,
            else => |term| {
                std.debug.print("zrust: rustc was terminated: {f}\n", .{term});
                return 1;
            },
        };
    }
    const result = std.process.run(arena, init.io, .{
        .argv = argv,
        .environ_map = &environ,
        .stdout_limit = .limited(64 * 1024 * 1024),
        .stderr_limit = .limited(64 * 1024 * 1024),
    }) catch |err| {
        std.debug.print("zrust: cannot run `{s}`: {s}\n", .{ shown, @errorName(err) });
        return 2;
    };
    try writeStdio(init.io, result.stdout, result.stderr);
    const code: u8 = switch (result.term) {
        .exited => |status| status,
        else => |term| {
            std.debug.print("zrust: rustc was terminated: {f}\n", .{term});
            return 1;
        },
    };
    if (code == 0) {
        // A file that changed while rustc ran may have been read before or after.
        const after = CachedCrate.of(arena, init.io, remapped, &environ);
        if (after) |crate| if (std.mem.eql(u8, &crate.digest, &cached.?.digest)) {
            crate_cache.store(arena, init.io, crate.dir, crate.digest, crate.inv, &environ, crate.root, result.stderr, result.stdout);
        };
    }
    return code;
}

const Remap = struct { args: []const []const u8, root: ?[]const u8 };

fn withWorkspaceRemap(
    arena: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: *const std.process.Environ.Map,
) !Remap {
    const cache_on = crate_cache.enabled(env.get(crate_cache.dir_env)) or
        crate_cache.enabled(env.get("ZRUST_OBJECT_CACHE"));
    if (!workspace_path.relocateEnabled(env.get(workspace_path.relocate_env), cache_on) or workspace_path.alreadyRemaps(args)) {
        return .{ .args = args, .root = workspace_path.findRoot(arena, io, args, env) };
    }
    const root = workspace_path.findRoot(arena, io, args, env) orelse return .{ .args = args, .root = null };
    const flags = try workspace_path.remapFlags(arena, root);
    return .{ .args = try std.mem.concat(arena, []const u8, &.{ args, flags }), .root = root };
}

fn writeStdio(io: std.Io, stdout_bytes: []const u8, stderr_bytes: []const u8) !void {
    if (stdout_bytes.len != 0) {
        var buf: [1024]u8 = undefined;
        var out: std.Io.File.Writer = .init(.stdout(), io, &buf);
        try out.interface.writeAll(stdout_bytes);
        try out.interface.flush();
    }
    if (stderr_bytes.len != 0) {
        var buf: [1024]u8 = undefined;
        var err: std.Io.File.Writer = .init(.stderr(), io, &buf);
        try err.interface.writeAll(stderr_bytes);
        try err.interface.flush();
    }
}

/// A compilation that the crate cache can answer or keep.
const CachedCrate = struct {
    dir: []const u8,
    inv: crate_cache.Invocation,
    root: []const u8,
    digest: cache.Fingerprint,

    fn of(arena: std.mem.Allocator, io: std.Io, remapped: Remap, env: *const std.process.Environ.Map) ?CachedCrate {
        const dir = env.get(crate_cache.dir_env);
        if (!crate_cache.enabled(dir)) return null;
        const inv = crate_cache.Invocation.read(remapped.args);
        if (!inv.cacheable()) return null;
        const root = remapped.root orelse return null;
        const digest = crate_cache.key(arena, io, remapped.args, env, root) catch return null;
        return .{ .dir = dir.?, .inv = inv, .root = root, .digest = digest };
    }

    /// Whether the outputs were there, and are restored.
    fn restore(crate: CachedCrate, init: std.process.Init, env: *const std.process.Environ.Map) !bool {
        const arena = init.arena.allocator();
        const target_dir = env.get("CARGO_TARGET_DIR");
        const hit = crate_cache.fetch(arena, init.io, crate.dir, crate.digest, crate.inv, crate.root, target_dir) orelse
            return false;
        try writeStdio(init.io, hit.stdout, hit.stderr);
        if (env.get("ZRUST_CACHE_VERBOSE")) |verbose| {
            if (verbose.len != 0 and !std.mem.eql(u8, verbose, "0")) {
                std.debug.print("zrust: crate cache: hit {s}\n", .{crate.inv.crate_name orelse "?"});
            }
        }
        return true;
    }
};

/// The arguments rustc gets: `rustc_args`, without `-C incremental` if the crate is not to be compiled incrementally
/// (`incremental.zig`). Unless none is, the shim is told where to record the crate's size: `auto` chooses by it the next
/// time, and the record also says that the crate was compiled before.
fn chooseIncremental(
    io: std.Io,
    arena: std.mem.Allocator,
    rustc_args: []const []const u8,
    mode: incremental.Mode,
    environ: *std.process.Environ.Map,
) ![]const []const u8 {
    // The variable is the driver's own: one inherited from elsewhere would have the shim write to a file of another
    // crate.
    _ = environ.swapRemove(incremental.size_file_env);
    switch (mode) {
        .never => return incremental.without(arena, rustc_args),
        .always, .auto => {},
    }
    const size_file = try incremental.sizeFile(arena, rustc_args, .read(rustc_args)) orelse return rustc_args;
    try environ.put(incremental.size_file_env, size_file);
    if (mode == .always) return rustc_args;
    // A file that is missing, longer than a size or not a size is a crate of unknown size.
    const recorded = std.Io.Dir.cwd().readFileAlloc(io, size_file, arena, .limited(incremental.size_read_limit)) catch null;
    const size = if (recorded) |text| incremental.parseSize(text) else null;
    return if (incremental.keeps(size)) rustc_args else incremental.without(arena, rustc_args);
}

/// The command that starts the pinned nightly's rustc: `ZRUST_RUSTC` if set, else the rustc `zig build` found for the
/// channel (`rustup which`), else, if that file is gone (the toolchain was removed or reinstalled elsewhere),
/// `rustup run <channel> rustc`, which costs a rustup process on every compilation but finds it wherever it is.
pub fn pinnedRustc(init: std.process.Init, arena: std.mem.Allocator) ![]const []const u8 {
    if (init.environ_map.get(rustc_env)) |path| {
        if (path.len != 0) return try arena.dupe([]const u8, &.{path});
    }
    const found = build_options.rustc_path;
    if (found.len != 0) {
        if (std.Io.Dir.cwd().access(init.io, found, .{})) |_| {
            return try arena.dupe([]const u8, &.{found});
        } else |_| {}
    }
    return try arena.dupe([]const u8, &.{ "rustup", "run", build_options.rust_toolchain, "rustc" });
}

fn dumpZrmir(init: std.process.Init, rustc_args: []const []const u8, out: *std.Io.Writer) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    const source = for (rustc_args) |arg| {
        if (!std.mem.startsWith(u8, arg, "-")) break arg;
    } else {
        std.debug.print("zrust: dump-zrmir needs a source file\n{s}", .{usage});
        return 2;
    };

    // A directory of its own per source file: what is in it afterwards is exactly this dump, so stale modules of an
    // earlier run can be removed without touching anything the user put anywhere.
    const out_dir = try std.fs.path.join(arena, &.{ default_out_dir, "zrmir", std.fs.path.stem(source) });
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, out_dir);
    for (try zrmirFiles(arena, io, out_dir)) |name| {
        var dir = try cwd.openDir(io, out_dir, .{});
        defer dir.close(io);
        try dir.deleteFile(io, name);
    }

    const argv = try std.mem.concat(arena, []const u8, &.{ rustc_args, &.{ "--out-dir", out_dir } });
    const code = try runRustc(init, argv, .{ .zrmir_only = true });
    if (code != 0) return code;

    for (try zrmirFiles(arena, io, out_dir)) |name| {
        try out.print("{s}\n", .{try std.fs.path.join(arena, &.{ out_dir, name })});
    }
    try out.flush();
    return 0;
}

/// The names of the ZRMIR modules in `path`, sorted.
fn zrmirFiles(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".zrmir")) {
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.items;
}

test "build respects both forms of rustc output options" {
    try std.testing.expect(namesOutput(&.{ "hello.rs", "-ohello" }));
    try std.testing.expect(namesOutput(&.{ "hello.rs", "-o", "hello" }));
    try std.testing.expect(namesOutput(&.{ "hello.rs", "--out-dir=bin" }));
    try std.testing.expect(namesOutput(&.{ "hello.rs", "--out-dir", "bin" }));
    try std.testing.expect(!namesOutput(&.{ "hello.rs", "-O" }));
}
