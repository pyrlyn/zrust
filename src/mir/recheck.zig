//! A checked library can repeat its frontend command in a fresh directory.
//! The compiler path comes from the current driver. Never invoke a shell,
//! reuse Cargo's output directory or carry a jobserver across processes.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const cli = @import("../rustc_args.zig");
const inputs = @import("inputs.zig");
const keying = @import("adapter_key.zig");
const Bytes = []const u8;
const Dir = std.Io.Dir;
const Env = std.process.Environ.Map;
const eql = std.mem.eql;
const starts = std.mem.startsWith;

pub const flag = "ZRUST_MIR_RECHECK";

// Cargo's package metadata and jobserver are per-invocation. They may
// not become new inputs on the direct path. The fresh dep-info must
// reproduce every previous env read, including its value digest.
fn environment(arena: std.mem.Allocator, env: *const Env) !cache.Fingerprint {
    const names = try arena.dupe(Bytes, env.keys());
    std.mem.sort(Bytes, names, {}, keying.lessThan);
    var hash = cache.Hasher.init();
    hash.env("RUSTUP_HOME", try keying.rustupHome(arena, env));
    outer: for (names) |name| {
        if (starts(u8, name, "CARGO_PKG_")) continue;
        // Homebrew's rustup is a script that sets this for itself: where to
        // look up a default toolchain. RUSTUP_TOOLCHAIN is set and wins.
        if (eql(u8, name, "RUSTUP_OVERRIDE_UNIX_FALLBACK_SETTINGS")) continue;
        for ([_]Bytes{
            "CARGO",                   "CARGO_HOME",         "CARGO_MANIFEST_DIR", "CARGO_MANIFEST_PATH",  "CARGO_CRATE_NAME",
            "CARGO_PRIMARY_PACKAGE",   "CARGO_MAKEFLAGS",    "RUSTUP_HOME",        "RUST_RECURSION_COUNT", "RUSTC_WRAPPER",
            "RUSTC_WORKSPACE_WRAPPER", "ZRUST_MIR_IDENTITY", "ZRUST_MIR_STORE",    "ZRUST_MIR_WARM",       flag,
            "_",                       "SHLVL",              "PWD",                "OLDPWD",               "CARGO_WORKSPACE_DIR",
        }) |managed| if (eql(u8, name, managed)) continue :outer;
        hash.env(name, env.get(name));
    }
    return hash.final();
}

test "what rustup and Cargo add for their own use is no environment change" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: Env = .init(arena);
    try env.put("HOME", "/home/user");
    try env.put("RUSTUP_TOOLCHAIN", "pinned");
    const before = try environment(arena, &env);

    try env.put("RUSTUP_OVERRIDE_UNIX_FALLBACK_SETTINGS", "/opt/homebrew/etc/rustup/settings.toml");
    try env.put("RUST_RECURSION_COUNT", "1");
    try env.put("CARGO_PKG_NAME", "parser");
    try std.testing.expectEqual(before, try environment(arena, &env));

    try env.put("RUSTUP_TOOLCHAIN", "other");
    try std.testing.expect(!eql(u8, &before, &try environment(arena, &env)));
    try env.put("RUSTUP_TOOLCHAIN", "pinned");
    try env.put("PROJECT_SETTING", "changed");
    try std.testing.expect(!eql(u8, &before, &try environment(arena, &env)));
}

pub const Recipe = struct {
    argv: []const Bytes,
    cwd: Bytes,
    env: cache.Fingerprint,

    pub fn capture(init: std.process.Init, argv: []const Bytes) !?Recipe {
        if (!init.environ_map.contains(flag)) return null;
        for ([_]Bytes{ "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS" }) |name| {
            if (init.environ_map.get(name)) |value| if (value.len != 0) return null;
        }
        const arena = init.arena.allocator();
        // User-supplied cfg strings can contain private values. Only the
        // feature selections produced by Cargo belong in a stored command.
        for (argv, 0..) |arg, i| {
            if (starts(u8, arg, "--cfg=")) return null;
            if (eql(u8, arg, "--cfg") and (i + 1 >= argv.len or !starts(u8, argv[i + 1], "feature=\""))) return null;
        }
        return .{ .argv = argv, .cwd = try std.process.currentPathAlloc(init.io, arena), .env = try environment(arena, init.environ_map) };
    }

    // Reproduce rustup's Darwin search prefix from the verified sysroot.
    // Never restore a dynamic loader path supplied by a cache entry.
    pub fn directEnv(self: Recipe, init: std.process.Init, base: *const Env, compiler: Bytes) !Env {
        const arena = init.arena.allocator();
        var env = try base.clone(arena);
        _ = env.swapRemove("CARGO_MAKEFLAGS");
        // A rustup proxy must resolve the same pinned toolchain even when
        // the selected workspace has its own rust-toolchain.toml.
        try env.put("RUSTUP_TOOLCHAIN", @import("build_options").rust_toolchain ++ "-" ++ @import("../cargo.zig").target);
        if (eql(u8, &self.env, &try environment(arena, &env))) return env;
        const key = "DYLD_FALLBACK_LIBRARY_PATH";
        var lines = std.mem.splitScalar(u8, compiler, '\n');
        const root = lines.first();
        const tail = env.get(key) orelse try std.mem.concat(arena, u8, &.{ env.get("HOME") orelse return error.ChangedEnvironment, "/lib:/usr/local/lib:/usr/lib" });
        try env.put(key, try std.mem.concat(arena, u8, &.{ root, "/lib:", tail }));
        if (!eql(u8, &self.env, &try environment(arena, &env))) return error.ChangedEnvironment;
        return env;
    }

    pub fn validate(self: Recipe, init: std.process.Init, rustc: Bytes, root: Bytes, kind: union(enum) { caller: Bytes, dependency: Bytes }, command: inputs.Command) !void {
        const arena = init.arena.allocator();
        if (self.argv.len < 2 or !eql(u8, self.argv[0], rustc) or !eql(u8, self.cwd, root)) return error.ChangedCommand;
        const parsed = try inputs.Command.parse(arena, self.argv);
        if (!eql(u8, parsed.root, command.root)) return error.ChangedCommand;
        if (!eql(u8, parsed.dep_info, command.dep_info)) return error.ChangedCommand;
        for ([_][2][]const Bytes{ .{ parsed.files, command.files }, .{ parsed.dirs, command.dirs } }) |lists| {
            if (lists[0].len != lists[1].len) return error.ChangedCommand;
            for (lists[0], lists[1]) |a, b| if (!eql(u8, a, b)) return error.ChangedCommand;
        }
        var output = false;
        var name: ?Bytes = null;
        var target = false;
        var emit = false;
        var backend = false;
        var linker = false;
        for (self.argv, 0..) |_, i| {
            const opt = cli.optionAt(self.argv, i) orelse continue;
            switch (opt.name) {
                .crate_name => name = opt.value,
                .target => target = true,
                .emit => emit = true,
                .out_dir => {
                    if (output or opt.args != 2) return error.ChangedCommand;
                    output = true;
                },
                .unstable => if (cli.namedValue(opt.value, "codegen-backend")) |value| {
                    if (backend or !eql(u8, value, if (kind == .caller) kind.caller else return error.ChangedCommand)) return error.ChangedCommand;
                    backend = true;
                },
                .codegen => {
                    if (cli.namedValue(opt.value, "linker")) |value| {
                        if (linker or !eql(u8, value, "/dev/null")) return error.ChangedCommand;
                        linker = true;
                    }
                    if (cli.namedValue(opt.value, "extra-filename")) |value| {
                        if (std.mem.indexOfScalar(u8, value, '/') != null) return error.ChangedCommand;
                    }
                },
                else => {},
            }
        }
        if (!output or !target or !emit) return error.ChangedCommand;
        if (kind == .caller) {
            if (!backend or !linker) return error.ChangedCommand;
        } else if (!eql(u8, name orelse return error.ChangedCommand, kind.dependency) or backend or linker) return error.ChangedCommand;
    }

    pub fn run(self: Recipe, init: std.process.Init, env: *const Env, rustc: Bytes, expected: Bytes) !Bytes {
        const dir = try scratch(init);
        defer cleanup(init.io, dir);
        return self.runIn(init, env, rustc, expected, dir);
    }

    pub fn runIn(self: Recipe, init: std.process.Init, env: *const Env, rustc: Bytes, expected: Bytes, dir: Bytes) !Bytes {
        const arena = init.arena.allocator();
        const io = init.io;
        var args: std.ArrayList(Bytes) = .empty;
        try args.append(arena, rustc);
        for (self.argv[1..], 1..) |arg, i| {
            // Without Cargo there is no renderer for the JSON diagnostic stream.
            if (starts(u8, arg, "--error-format=") or starts(u8, arg, "--json=")) continue;
            try args.append(arena, if (eql(u8, self.argv[i - 1], "--out-dir")) dir else arg);
        }
        const command = try inputs.Command.parse(arena, args.items);
        if (!eql(u8, std.fs.path.dirname(command.dep_info) orelse return error.ChangedCommand, dir)) return error.ChangedCommand;
        const result = try std.process.run(arena, io, .{ .argv = args.items, .environ_map = env, .cwd = .{ .path = self.cwd } });
        if (result.stderr.len != 0) std.debug.print("{s}", .{result.stderr});
        if (result.term != .exited) return error.FrontendTerminated;
        if (result.term.exited != 0) return error.RecheckFailed;
        const actual = try command.manifest(init);
        if (!try inputs.sameInputs(arena, expected, actual)) return error.ChangedInputs;
        return result.stdout;
    }
};

pub fn scratch(init: std.process.Init) !Bytes {
    const arena = init.arena.allocator();
    const io = init.io;
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const dir = try std.fmt.allocPrint(arena, "/private/tmp/zrust-recheck-{s}", .{std.fmt.bytesToHex(nonce, .lower)});
    try Dir.createDirAbsolute(io, dir, .fromMode(0o700));
    return dir;
}

pub fn cleanup(io: std.Io, dir: Bytes) void {
    Dir.cwd().deleteTree(io, dir) catch |err| std.debug.print("zrust-run-mir: cleanup {s}: {s}\n", .{ dir, @errorName(err) });
}
