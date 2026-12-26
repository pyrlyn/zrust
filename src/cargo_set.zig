//! Prepared sets of compiled Cargo units (docs/CARGO_SETS.md). `zrust cargo prepare` keeps the dependency units of a
//! finished native dev build in a local store. A later build into an empty target directory puts them in place, and
//! Cargo's own fingerprints then decide, unit by unit, what is fresh.
//!
//! The key holds what Cargo does not check for itself, and what would leave no unit fresh anyway. Every file is
//! hashed where it was put before Cargo starts. A set that fails for any reason is a miss that is named, never a
//! failed build: Cargo then compiles everything.

const std = @import("std");
const cache = @import("frontend_cache.zig");
const reuse = @import("cargo_reuse.zig");
const object_cache = @import("object_cache.zig");
const cli = @import("rustc_args.zig");
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const endsWith = std.mem.endsWith;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;

/// The directory of the store. Unset or empty leaves prepared sets off.
pub const store_env = "ZRUST_CARGO_SETS";
const layout_version = "zrust-cargo-set-1";
const inputs_name = "inputs";
const manifest_name = "manifest";
/// The target directory without the files that are linked, so that one call clones all of it.
const units_name = "units";
/// The files that are linked, under the same paths.
const libraries_name = "libraries";
/// Added to the name of a set that failed its check: it is never looked up again, and stays for inspection.
const rejected_suffix = ".rejected";
const read_buffer_len = 256 * 1024;
/// A lockfile, a Cargo configuration file or the output of `cc --version`.
const small_file_limit = 64 * 1024 * 1024;

// ---- Inputs and the key -----------------------------------------------------------------------------------------

/// Cargo arguments that say how to build and not what: they change no unit. True for those that take a value.
const neutral_args = std.StaticStringMap(bool).initComptime(.{
    .{ "-j", true },         .{ "--jobs", true },        .{ "--message-format", true }, .{ "--color", true },
    .{ "--timings", false }, .{ "-v", false },           .{ "-vv", false },             .{ "--verbose", false },
    .{ "-q", false },        .{ "--quiet", false },      .{ "--offline", false },       .{ "--locked", false },
    .{ "--frozen", false },  .{ "--keep-going", false },
});

/// The arguments after the subcommand and before `--` that select what is built.
fn selection(arena: Allocator, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(u8, arg, "--")) break;
        if (neutral_args.get(arg)) |takes_value| {
            if (takes_value) i += 1;
            continue;
        }
        const name = arg[0 .. std.mem.indexOfScalar(u8, arg, '=') orelse arg.len];
        if (name.len < arg.len and neutral_args.has(name)) continue;
        if (startsWith(u8, arg, "-j") and !startsWith(u8, arg, "--")) continue;
        try out.append(arena, arg);
    }
    return out.items;
}

/// Variables that change no unit, or that the rest of the key and the target directory stand for.
const neutral_env = std.StaticStringMap(void).initComptime(.{
    .{"CARGO_TARGET_DIR"},    .{"CARGO_BUILD_BUILD_DIR"},     .{"CARGO_BUILD_TARGET_DIR"}, .{"CARGO_BUILD_JOBS"},
    .{"CARGO_LOG"},           .{"CARGO_MAKEFLAGS"},           .{"CARGO"},                  .{"RUST_LOG"},
    .{"RUST_BACKTRACE"},      .{"RUST_TEST_THREADS"},         .{"RUST_RECURSION_COUNT"},   .{store_env},
    .{"ZRUST_BACKEND_AUDIT"}, .{"ZRUST_CACHE_VERBOSE"},       .{"ZRUST_FRONTEND_JOBS"},    .{"ZRUST_CODEGEN_THREADS"},
    .{"ZRUST_OBJECT_CACHE"},  .{"ZRUST_OBJECT_CACHE_MAX_MB"}, .{"ZRUST_CRATE_CACHE"},
    .{"ZRUST_RELOCATE_WORKSPACE"},
});

/// Build scripts find their tools in `PATH` and need not say so, hence it counts. So does everything Cargo, rustc,
/// the `cc` crate and Apple's tools take from the environment.
fn counts(name: []const u8) bool {
    if (neutral_env.has(name) or startsWith(u8, name, "CARGO_TERM_") or startsWith(u8, name, "CARGO_NET_") or
        startsWith(u8, name, "ZRUST_JIT_")) return false;
    for ([_][]const u8{ "CARGO", "RUST", "ZRUST_", "CC", "CXX", "CPP", "CFLAGS", "AR", "LD", "LIBRARY_PATH", "CPATH", "PKG_CONFIG", "CMAKE", "TARGET_", "HOST_" }) |prefix| {
        if (startsWith(u8, name, prefix)) return true;
    }
    for ([_][]const u8{ "PATH", "SDKROOT", "DEVELOPER_DIR", "TOOLCHAINS", "MACOSX_DEPLOYMENT_TARGET" }) |exact| {
        if (eql(u8, name, exact)) return true;
    }
    return false;
}

pub fn lessName(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const Input = struct { name: []const u8, value: []const u8 };

/// The inputs as the store keeps them: a line each of a name and a hash. Hashes, because an environment can hold a
/// registry token.
fn describe(arena: Allocator, inputs: []const Input) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, layout_version ++ "\n");
    for (inputs) |input| try out.print(arena, "{x} {s}\n", .{ cache.contentsHash(input.value), input.name });
    return out.items;
}

/// The names of the inputs that two descriptions do not agree on.
fn differences(arena: Allocator, a: []const u8, b: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][2][]const u8{ .{ a, b }, .{ b, a } }) |pair| {
        var lines = std.mem.tokenizeScalar(u8, pair[0], '\n');
        next: while (lines.next()) |line| {
            var others = std.mem.tokenizeScalar(u8, pair[1], '\n');
            while (others.next()) |other| if (eql(u8, line, other)) continue :next;
            const name = line[if (std.mem.indexOfScalar(u8, line, ' ')) |space| space + 1 else 0..];
            for (out.items) |known| if (eql(u8, known, name)) continue :next;
            try out.append(arena, name);
        }
    }
    return out.items;
}

/// What a failed command says is an input too: the same failure is the same environment.
fn outputOf(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, argv: []const []const u8) []const u8 {
    const result = std.process.run(arena, io, .{ .argv = argv, .environ_map = env }) catch |err| return @errorName(err);
    return std.mem.trim(u8, result.stdout, " \n");
}

/// The C compiler of build scripts: its path, size and modification time. Asking it for its version would take longer
/// than everything else the key needs.
fn compiler(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map) ![]const u8 {
    const name = env.get("CC") orelse "cc";
    var path: ?[]const u8 = if (std.mem.indexOfScalar(u8, name, '/') != null) name else null;
    if (path == null) {
        var dirs = std.mem.tokenizeScalar(u8, env.get("PATH") orelse "", ':');
        while (dirs.next()) |dir| {
            const found = try std.fs.path.join(arena, &.{ dir, name });
            if (Dir.cwd().access(io, found, .{})) |_| {
                path = found;
                break;
            } else |_| {}
        }
    }
    // Apple's `/usr/bin` holds stubs that run the tool of the selected Xcode.
    if (path) |stub| if (startsWith(u8, stub, "/usr/bin/")) {
        path = outputOf(arena, io, env, &.{ "xcrun", "--sdk", "macosx", "--find", std.fs.path.basename(stub) });
    };
    if (path) |found| if (Dir.cwd().statFile(io, found, .{})) |stat| {
        return std.fmt.allocPrint(arena, "{s}\n{d} {d}", .{ found, stat.size, stat.mtime.nanoseconds });
    } else |_| {};
    // A command with arguments, such as `ccache clang`.
    return outputOf(arena, io, env, &.{ "sh", "-c", try std.mem.concat(arena, u8, &.{ name, " --version" }) });
}

fn readOr(arena: Allocator, io: std.Io, path: []const u8, missing: []const u8) []const u8 {
    return Dir.cwd().readFileAlloc(io, path, arena, .limited(small_file_limit)) catch missing;
}

/// The directory of the nearest `Cargo.lock` from the manifest upwards, which is the workspace's.
fn workspaceRoot(arena: Allocator, io: std.Io, args: []const []const u8) !?[]const u8 {
    var start: []const u8 = ".";
    for (args, 0..) |arg, i| {
        if (eql(u8, arg, "--")) break;
        const manifest = cli.namedValue(arg, "--manifest-path") orelse
            if (eql(u8, arg, "--manifest-path") and i + 1 < args.len) args[i + 1] else continue;
        start = std.fs.path.dirname(manifest) orelse ".";
    }
    var dir: []const u8 = Dir.cwd().realPathFileAlloc(io, start, arena) catch return null;
    while (true) {
        if (Dir.cwd().access(io, try std.fs.path.join(arena, &.{ dir, "Cargo.lock" }), .{})) |_| return dir else |_| {}
        dir = std.fs.path.dirname(dir) orelse return null;
    }
}

fn collect(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, namespace: []const u8, args: []const []const u8) !?[]const Input {
    const root = try workspaceRoot(arena, io, args) orelse return null;
    var inputs: std.ArrayList(Input) = .empty;
    // The name of the namespace is the hash of the toolchain, the target, the backend and the contents and paths of
    // ZRust's own programs (`cargo.zig`).
    try inputs.append(arena, .{ .name = "the toolchain, the backend or ZRust itself", .value = std.fs.path.basename(namespace) });
    try inputs.append(arena, .{ .name = "Cargo.lock", .value = readOr(arena, io, try std.fs.path.join(arena, &.{ root, "Cargo.lock" }), "") });
    // Debug information, `env!` and the outputs of build scripts hold absolute paths.
    try inputs.append(arena, .{ .name = "the workspace path", .value = root });
    const home = env.get("CARGO_HOME") orelse try std.fs.path.join(arena, &.{ env.get("HOME") orelse "", ".cargo" });
    try inputs.append(arena, .{ .name = "the Cargo home path", .value = home });

    const cwd = Dir.cwd().realPathFileAlloc(io, ".", arena) catch return null;
    var configs: std.ArrayList(u8) = .empty;
    var dir: ?[]const u8 = cwd;
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        for ([_][]const u8{ ".cargo/config.toml", ".cargo/config" }) |name| {
            const path = try std.fs.path.join(arena, &.{ d, name });
            try configs.print(arena, "{s}\n{s}\n", .{ path, readOr(arena, io, path, "") });
        }
    }
    for ([_][]const u8{ "config.toml", "config" }) |name| {
        try configs.print(arena, "{s}\n", .{readOr(arena, io, try std.fs.path.join(arena, &.{ home, name }), "")});
    }
    try inputs.append(arena, .{ .name = "the Cargo configuration", .value = configs.items });
    try inputs.append(arena, .{ .name = "features or the selected packages", .value = try std.mem.join(arena, "\x00", try selection(arena, args)) });

    // What build scripts compile and link with. Cargo knows nothing of either.
    try inputs.append(arena, .{ .name = "the C compiler", .value = try compiler(arena, io, env) });
    const sdk = outputOf(arena, io, env, &.{ "xcrun", "--sdk", "macosx", "--show-sdk-path" });
    const version = readOr(arena, io, try std.fs.path.join(arena, &.{ sdk, "System/Library/CoreServices/SystemVersion.plist" }), "");
    try inputs.append(arena, .{ .name = "the SDK", .value = try std.mem.concat(arena, u8, &.{ sdk, "\n", version }) });

    const names = try arena.dupe([]const u8, env.keys());
    std.mem.sort([]const u8, names, {}, lessName);
    for (names) |name| if (counts(name)) {
        try inputs.append(arena, .{ .name = try std.fmt.allocPrint(arena, "${s}", .{name}), .value = env.get(name).? });
    };
    return inputs.items;
}

// ---- The manifest -----------------------------------------------------------------------------------------------

/// How a file gets into the target directory.
const Placing = enum {
    /// A name for the store's own file: rustc's output for a package whose source never changes. rustc and the
    /// linker replace these files and never write into them. The pages stay cached, and macOS does not check the
    /// signature of a proc macro again, which cost over a second for a cloned set.
    link,
    /// A copy of its own, for whatever Cargo or a build script may write to, and for units of the workspace.
    clone,
    /// A copy of its own of an output that the unit's reuse record has under a second name, which is made again in the
    /// target instead of being kept twice.
    retained,
};

pub const Entry = struct { placing: Placing, size: u64, hash: cache.Fingerprint, path: []const u8 };

fn endsWithAny(path: []const u8, extensions: []const []const u8) bool {
    for (extensions) |ext| if (endsWith(u8, path, ext)) return true;
    return false;
}

/// The files of a unit of an external package that are linked.
const linked_in_units = [_][]const u8{ ".rlib", ".rmeta", ".zrgenerics", ".dylib" };
/// The files of an incremental session that are linked: rustc replaces them in the next session, and under `-C
/// incremental` it gives each compilation's objects names of their own. The lock of a session and the shim's records
/// in it are written in place.
const linked_in_sessions = [_][]const u8{ ".o", ".bin", ".rmeta" };

/// The largest files come first: hashing starts with them and no thread is left alone with one at the end.
pub fn printManifest(arena: Allocator, entries: []Entry) ![]const u8 {
    std.mem.sort(Entry, entries, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return if (a.size != b.size) a.size > b.size else std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    var out: std.ArrayList(u8) = .empty;
    for (entries) |entry| try out.print(arena, "{s} {d} {x} {s}\n", .{ @tagName(entry.placing), entry.size, entry.hash, entry.path });
    // The last line covers the rest, so a manifest cut short or edited is told from a whole one.
    try out.print(arena, "end {x}\n", .{cache.contentsHash(out.items)});
    return out.items;
}

/// Null for anything `printManifest` did not write. A path that leaves the target directory is refused: the store is
/// trusted, but nothing is written outside of the target because of a line in a file.
pub fn parseManifest(arena: Allocator, text: []const u8) !?[]const Entry {
    const digits = cache.fingerprint_len * 2;
    const tail = "end ".len + digits + 1;
    if (text.len < tail) return null;
    const body = text[0 .. text.len - tail];
    var end: [tail]u8 = undefined;
    if (!eql(u8, text[body.len..], std.fmt.bufPrint(&end, "end {x}\n", .{cache.contentsHash(body)}) catch unreachable)) return null;
    var out: std.ArrayList(Entry) = .empty;
    var lines = std.mem.tokenizeScalar(u8, body, '\n');
    while (lines.next()) |line| {
        var words = std.mem.splitScalar(u8, line, ' ');
        const placing = std.meta.stringToEnum(Placing, words.next().?) orelse return null;
        const size = std.fmt.parseInt(u64, words.next() orelse return null, 10) catch return null;
        const hex = words.next() orelse return null;
        const path = words.rest();
        if (hex.len != digits or path.len == 0 or std.fs.path.isAbsolute(path)) return null;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| if (part.len == 0 or eql(u8, part, "..") or eql(u8, part, ".")) return null;
        var entry: Entry = .{ .placing = placing, .size = size, .hash = undefined, .path = path };
        _ = std.fmt.hexToBytes(&entry.hash, hex) catch return null;
        try out.append(arena, entry);
    }
    return out.items;
}

pub fn hashFile(io: std.Io, dir: Dir, path: []const u8) !cache.Fingerprint {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.Blake3.init(.{});
    var buffer: [read_buffer_len]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        hasher.update(buffer[0..n]);
    }
    var out: cache.Fingerprint = undefined;
    hasher.final(&out);
    return out;
}

/// Links the libraries into a clone of the other files and hashes every file in its place, on as many threads as there
/// are cores.
const Placer = struct {
    io: std.Io,
    from: Dir,
    to: Dir,
    entries: []const Entry,
    next: std.atomic.Value(usize) = .init(0),
    /// The entry that failed first, if any did, and how.
    failed: std.atomic.Value(usize) = .init(none),
    cause: anyerror = error.Corrupt,

    const none = std.math.maxInt(usize);

    fn one(placer: *Placer, entry: Entry) !void {
        switch (entry.placing) {
            .link => placer.from.hardLink(entry.path, placer.to, entry.path, placer.io, .{}) catch
                try copy(placer.io, placer.from, placer.to, entry.path),
            .clone => {},
            .retained => {
                const at = std.mem.lastIndexOf(u8, entry.path, "/out/") orelse return error.Corrupt;
                var buffer: [std.fs.max_path_bytes]u8 = undefined;
                const second = try std.fmt.bufPrint(&buffer, "{s}/{s}/{s}", .{ entry.path[0..at], reuse.folder, &reuse.blobName(entry.path[at + "/out/".len ..]) });
                try placer.to.hardLink(entry.path, placer.to, second, placer.io, .{});
            },
        }
        if (!eql(u8, &try hashFile(placer.io, placer.to, entry.path), &entry.hash)) return error.Corrupt;
        if (endsWith(u8, entry.path, ".dylib")) placer.mapProcMacro(entry.path);
    }

    /// The system checks a library when it is first mapped as code, 20 to 100 ms for each one. rustc loads the proc
    /// macros one after another and would wait for every check; here the checks run on all the threads.
    fn mapProcMacro(placer: *Placer, path: []const u8) void {
        const file = placer.to.openFile(placer.io, path, .{}) catch return;
        defer file.close(placer.io);
        const size = file.length(placer.io) catch return;
        // A build script can leave an empty file of that name, and the standard library takes an empty mapping for a bug.
        if (size == 0) return;
        const image = std.posix.mmap(null, size, .{ .READ = true, .EXEC = true }, .{ .TYPE = .PRIVATE }, file.handle, 0) catch return;
        std.posix.munmap(image);
    }

    fn work(placer: *Placer) void {
        while (placer.failed.load(.monotonic) == none) {
            const index = placer.next.fetchAdd(1, .monotonic);
            if (index >= placer.entries.len) return;
            placer.one(placer.entries[index]) catch |err| {
                if (placer.failed.cmpxchgStrong(none, index, .monotonic, .monotonic) == null) placer.cause = err;
                return;
            };
        }
    }

    /// The path that is not what was stored. A full disk, say, is an error and no fault of the set.
    fn run(placer: *Placer) !?[]const u8 {
        var group: std.Io.Group = .init;
        for (1..std.Thread.getCpuCount() catch 1) |_| group.async(placer.io, work, .{placer});
        placer.work();
        try group.await(placer.io);
        const index = placer.failed.load(.monotonic);
        if (index == none) return null;
        return if (placer.cause == error.Corrupt or placer.cause == error.FileNotFound) placer.entries[index].path else placer.cause;
    }
};

/// A copy with the source's modification time and permissions, which Cargo compares.
fn copy(io: std.Io, from: Dir, to: Dir, path: []const u8) !void {
    object_cache.cloneFile(from, path, to, path) catch {
        const stat = try from.statFile(io, path, .{});
        try from.copyFile(path, to, path, io, .{});
        try to.setTimestamps(io, path, .{ .access_timestamp = .init(stat.mtime), .modify_timestamp = .init(stat.mtime) });
    };
}

// ---- Using a set ------------------------------------------------------------------------------------------------

fn say(comptime format: []const u8, args: anytype) void {
    std.debug.print("zrust: " ++ format ++ "\n", args);
}

const Set = struct { description: []const u8, name: []const u8 };

pub fn identify(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, namespace: []const u8, args: []const []const u8) !?Set {
    const inputs = try collect(arena, io, env, namespace, args) orelse return null;
    const description = try describe(arena, inputs);
    return .{ .description = description, .name = try std.fmt.allocPrint(arena, "{x}", .{cache.contentsHash(description)}) };
}

/// Why there is no set of these inputs: what separates them from the closest set there is.
fn explainMiss(arena: Allocator, io: std.Io, store: Dir, description: []const u8) ![]const u8 {
    var closest: ?[]const []const u8 = null;
    var entries = store.iterate();
    while (entries.next(io) catch null) |entry| {
        if (entry.kind != .directory or std.mem.indexOfScalar(u8, entry.name, '.') != null) continue;
        const path = try std.fs.path.join(arena, &.{ entry.name, inputs_name });
        const known = store.readFileAlloc(io, path, arena, .limited(small_file_limit)) catch continue;
        const different = try differences(arena, description, known);
        if (closest == null or different.len < closest.?.len) closest = different;
    }
    const different = closest orelse return "the store has no set";
    if (different.len == 0) return "the set of these inputs has no manifest";
    return std.fmt.allocPrint(arena, "changed since the closest set: {s}", .{try std.mem.join(arena, ", ", different)});
}

/// Fills the target directory `namespace`, which must not exist yet, from the set with the same inputs, if any.
pub fn install(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, namespace: []const u8, args: []const []const u8) !void {
    const store_path = env.get(store_env) orelse return;
    if (store_path.len == 0) return;
    if (Dir.cwd().access(io, namespace, .{})) |_| return else |_| {}
    const start = std.Io.Clock.awake.now(io);
    var store = Dir.cwd().openDir(io, store_path, .{ .iterate = true }) catch |err| {
        return say("no prepared Cargo set: cannot open the store {s}: {s}", .{ store_path, @errorName(err) });
    };
    defer store.close(io);
    const set = try identify(arena, io, env, namespace, args) orelse return say("no prepared Cargo set: no Cargo.lock", .{});
    const manifest = store.readFileAlloc(io, try std.fs.path.join(arena, &.{ set.name, manifest_name }), arena, .unlimited) catch {
        return say("no prepared Cargo set: {s}", .{try explainMiss(arena, io, store, set.description)});
    };
    // The description is checked against the key, the manifest against its last line and each file against the
    // manifest.
    const description = store.readFileAlloc(io, try std.fs.path.join(arena, &.{ set.name, inputs_name }), arena, .limited(small_file_limit)) catch "";
    const entries = if (eql(u8, description, set.description)) try parseManifest(arena, manifest) else null;
    // Under another name until it is whole: a build that starts meanwhile, or one after an interruption, never sees
    // half a target directory.
    const partial = try std.fmt.allocPrint(arena, "{s}.partial-{d}", .{ namespace, std.c.getpid() });
    errdefer Dir.cwd().deleteTree(io, partial) catch {};
    const bad = if (entries) |list| try place(arena, io, store, set.name, partial, list) else manifest_name;
    if (bad) |path| {
        Dir.cwd().deleteTree(io, partial) catch {};
        const rejected = try std.mem.concat(arena, u8, &.{ set.name, rejected_suffix });
        store.deleteTree(io, rejected) catch {};
        store.rename(set.name, store, rejected, io) catch {};
        return say("no prepared Cargo set: {s} in {s} is not what was stored, the set is put aside", .{ path, set.name });
    }
    Dir.cwd().rename(partial, Dir.cwd(), namespace, io) catch |err| {
        Dir.cwd().deleteTree(io, partial) catch {};
        return say("no prepared Cargo set: cannot fill {s}: {s}", .{ namespace, @errorName(err) });
    };
    const elapsed = start.durationTo(std.Io.Clock.awake.now(io));
    say("prepared Cargo set {s}: {d} files in {d} ms", .{ set.name[0..16], entries.?.len, elapsed.toMilliseconds() });
}

/// Null when every file is in place and is what was stored, else the path that is not.
fn place(arena: Allocator, io: std.Io, store: Dir, set: []const u8, partial: []const u8, entries: []const Entry) !?[]const u8 {
    const units = try std.fs.path.join(arena, &.{ set, units_name });
    try cloneTree(arena, io, store, units, partial);
    var from = try store.openDir(io, try std.fs.path.join(arena, &.{ set, libraries_name }), .{});
    defer from.close(io);
    var to = try Dir.cwd().openDir(io, partial, .{});
    defer to.close(io);
    var placer: Placer = .{ .io = io, .from = from, .to = to, .entries = entries };
    return placer.run();
}

/// A directory and all it holds, in one call where the file system can: it takes a tenth of the time the same files
/// take one by one.
fn cloneTree(arena: Allocator, io: std.Io, from: Dir, path: []const u8, to: []const u8) !void {
    if (std.fs.path.dirname(to)) |parent| try Dir.cwd().createDirPath(io, parent);
    if (object_cache.cloneFile(from, path, Dir.cwd(), to)) |_| return else |_| {}
    var source = try from.openDir(io, path, .{ .iterate = true });
    defer source.close(io);
    var dest = try Dir.cwd().createDirPathOpen(io, to, .{});
    defer dest.close(io);
    var walker = try source.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |found| {
        if (found.kind == .directory) try dest.createDirPath(io, found.path) else try copy(io, source, dest, found.path);
    }
}

// ---- Preparing a set --------------------------------------------------------------------------------------------

/// What Cargo says about the units of a build (`--message-format=json`).
pub const Message = struct {
    reason: []const u8,
    package_id: []const u8 = "",
    target: struct { kind: []const []const u8 = &.{}, name: []const u8 = "" } = .{},
    filenames: []const []const u8 = &.{},
    executable: ?[]const u8 = null,
    out_dir: []const u8 = "",
};

/// `<profile directories>/build/<package>/<hash>`, the directory of the unit a file of the target directory is in.
fn relativeTo(namespace: []const u8, path: []const u8) ?[]const u8 {
    const prefix = std.mem.trimEnd(u8, namespace, "/");
    if (!startsWith(u8, path, prefix) or path.len <= prefix.len + 1 or path[prefix.len] != '/') return null;
    return path[prefix.len + 1 ..];
}

fn unitOf(namespace: []const u8, path: []const u8) ?[]const u8 {
    const relative = relativeTo(namespace, path) orelse return null;
    const build = "/build/";
    const at = std.mem.indexOf(u8, relative, build) orelse return null;
    const package = std.mem.indexOfScalarPos(u8, relative, at + build.len, '/') orelse return null;
    return relative[0 .. std.mem.indexOfScalarPos(u8, relative, package + 1, '/') orelse return null];
}

/// The directory of the profile an artifact belongs to: `<target>/debug`. Programs are named where Cargo puts them for
/// people, `<target>/debug/app` or `<target>/debug/examples/app`, and libraries by their unit.
fn profileOf(namespace: []const u8, path: []const u8) ?[]const u8 {
    if (unitOf(namespace, path)) |unit| return unit[0..std.mem.indexOf(u8, unit, "/build/").?];
    const relative = relativeTo(namespace, path) orelse return null;
    const dir = std.fs.path.dirname(relative) orelse return null;
    return if (eql(u8, std.fs.path.basename(dir), "examples")) std.fs.path.dirname(dir) else dir;
}

const Unit = struct { path: []const u8, external: bool };

/// Where rustc keeps the incremental sessions of a crate: `directory` has one subdirectory for each way the crate is
/// compiled, named `<crate>-<hash>`.
const Sessions = struct { directory: []const u8, crate: []const u8 };

const Selection = struct { units: []const Unit, sessions: []const Sessions };

/// What a set is made of: the units of the packages the build does not make a program of, the build scripts of all,
/// and the incremental sessions of the packages it does make a program of. `external_only` leaves out the workspace's
/// own packages.
fn select(arena: Allocator, namespace: []const u8, messages: []const u8, external_only: bool) !Selection {
    var parsed: std.ArrayList(Message) = .empty;
    var lines = std.mem.tokenizeScalar(u8, messages, '\n');
    while (lines.next()) |line| {
        // A build script or a macro may print lines of its own.
        if (line[0] != '{') continue;
        const message = std.json.parseFromSliceLeaky(Message, arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        try parsed.append(arena, message);
    }
    var programs: std.StringHashMapUnmanaged(void) = .empty;
    for (parsed.items) |message| {
        if (message.executable != null and !isBuildScript(message)) try programs.put(arena, message.package_id, {});
    }
    var out: std.ArrayList(Unit) = .empty;
    var sessions: std.ArrayList(Sessions) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (parsed.items) |message| {
        const ran = eql(u8, message.reason, "build-script-executed");
        if (!ran and !eql(u8, message.reason, "compiler-artifact")) continue;
        const external = !startsWith(u8, message.package_id, "path+");
        if (!external and external_only) continue;
        if (!ran and !isBuildScript(message) and programs.contains(message.package_id)) {
            if (message.filenames.len == 0) continue;
            const profile = profileOf(namespace, message.filenames[0]) orelse continue;
            const crate = try arena.dupe(u8, message.target.name);
            std.mem.replaceScalar(u8, crate, '-', '_');
            const found: Sessions = .{ .directory = try std.fmt.allocPrint(arena, "{s}/incremental", .{profile}), .crate = crate };
            for (sessions.items) |known| {
                if (eql(u8, known.directory, found.directory) and eql(u8, known.crate, found.crate)) break;
            } else try sessions.append(arena, found);
            continue;
        }
        for (if (ran) &.{message.out_dir} else message.filenames) |path| {
            const unit = unitOf(namespace, path) orelse continue;
            if ((try seen.getOrPut(arena, unit)).found_existing) continue;
            try out.append(arena, .{ .path = unit, .external = external });
        }
    }
    return .{ .units = out.items, .sessions = sessions.items };
}

fn isBuildScript(message: Message) bool {
    for (message.target.kind) |kind| if (eql(u8, kind, "custom-build")) return true;
    return false;
}

/// Files of the target directory itself: Cargo's record of what rustc answered it, which it checks against rustc's
/// path and time, and the mark that keeps the directory out of backups.
const shared_files = [_][]const u8{ ".rustc_info.json", "CACHEDIR.TAG" };

/// The two trees of a set being made.
const Trees = struct { units: Dir, libraries: Dir };

/// Copies the directory `root` into the set. The loose objects beside an rlib are left out: the rlib holds them too, with their
/// debug information, and that is where the native runner reads them.
fn keepDirectory(arena: Allocator, io: std.Io, from: Dir, to: Trees, root: []const u8, linked: []const []const u8, entries: *std.ArrayList(Entry)) !void {
    const before = entries.items.len;
    errdefer entries.shrinkRetainingCapacity(before);
    var dir = try from.openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    try to.units.createDirPath(io, root);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |found| {
        const path = try std.fs.path.join(arena, &.{ root, found.path });
        if (std.mem.indexOfScalar(u8, path, '\n') != null) return error.Unsupported;
        switch (found.kind) {
            .directory => try to.units.createDirPath(io, path),
            .file => {
                if (endsWith(u8, path, ".rcgu.o")) continue;
                // The outputs under their first name are kept below; a file of the record that is no longer one of
                // them is left out, and the record then misses.
                if (startsWith(u8, found.path, reuse.folder ++ "/") and endsWith(u8, found.path, ".zr")) continue;
                if (retained(io, dir, found.path)) {
                    try keepFile(arena, io, from, to.units, path, .retained, entries);
                } else if (endsWithAny(path, linked)) {
                    try to.libraries.createDirPath(io, std.fs.path.dirname(path).?);
                    try keepFile(arena, io, from, to.libraries, path, .link, entries);
                } else try keepFile(arena, io, from, to.units, path, .clone, entries);
            },
            // A link could lead out of the set. Cargo builds a unit that is not in it.
            else => return error.Unsupported,
        }
    }
}

/// Whether the reuse record holds the output at `path`, relative to the unit, under its second name.
fn retained(io: std.Io, unit: Dir, path: []const u8) bool {
    if (!startsWith(u8, path, "out/")) return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const second = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ reuse.folder, &reuse.blobName(path["out/".len..]) }) catch return false;
    const record = unit.statFile(io, second, .{}) catch return false;
    const output = unit.statFile(io, path, .{}) catch return false;
    return record.kind == .file and record.inode == output.inode;
}

fn keepFile(arena: Allocator, io: std.Io, from: Dir, to: Dir, path: []const u8, placing: Placing, entries: *std.ArrayList(Entry)) !void {
    try copy(io, from, to, path);
    const stat = try to.statFile(io, path, .{});
    try entries.append(arena, .{ .placing = placing, .size = stat.size, .hash = try hashFile(io, to, path), .path = path });
}

/// Copies the incremental sessions of a crate into the set. A build without them compiles the whole crate for an edit
/// of one function. A session says itself which rustc, flags and ZRust it was made with, and those that find it
/// different do not use it.
fn keepSessions(arena: Allocator, io: std.Io, from: Dir, to: Trees, sessions: Sessions, entries: *std.ArrayList(Entry)) !void {
    var dir = from.openDir(io, sessions.directory, .{ .iterate = true }) catch |err| switch (err) {
        // A build without `-C incremental`.
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var found = dir.iterate();
    while (try found.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        // The hash has no `-`, a crate's name neither.
        const dash = std.mem.lastIndexOfScalar(u8, entry.name, '-') orelse continue;
        if (!eql(u8, entry.name[0..dash], sessions.crate)) continue;
        const path = try std.fs.path.join(arena, &.{ sessions.directory, entry.name });
        try keepDirectory(arena, io, from, to, path, &linked_in_sessions, entries);
    }
}

/// Stores the set of a build that succeeded, whose JSON messages are `messages`. `before` is what the inputs were when
/// the build started, null where Cargo had yet to write `Cargo.lock`.
pub fn save(arena: Allocator, io: std.Io, env: *const std.process.Environ.Map, namespace_path: []const u8, args: []const []const u8, messages: []const u8, external_only: bool, before: ?Set) !u8 {
    const store_path = env.get(store_env) orelse "";
    if (store_path.len == 0) {
        say("set {s} to the directory of the prepared sets", .{store_env});
        return 2;
    }
    const set = try identify(arena, io, env, namespace_path, args) orelse {
        say("cannot prepare a Cargo set: no Cargo.lock", .{});
        return 1;
    };
    // The units may come from the inputs as they were or as they are now, and a set is found by its inputs alone.
    if (before) |started| if (!eql(u8, started.name, set.name)) {
        const changed = try std.mem.join(arena, ", ", try differences(arena, started.description, set.description));
        say("cannot prepare a Cargo set: {s} changed during the build, run it again", .{changed});
        return 1;
    };
    const namespace = try Dir.cwd().realPathFileAlloc(io, namespace_path, arena);
    const selected = try select(arena, namespace, messages, external_only);
    var store = try Dir.cwd().createDirPathOpen(io, store_path, .{});
    defer store.close(io);
    const partial = try std.fmt.allocPrint(arena, "{s}.partial-{d}", .{ set.name, std.c.getpid() });
    errdefer store.deleteTree(io, partial) catch {};
    var from = try Dir.cwd().openDir(io, namespace, .{});
    defer from.close(io);
    const to: Trees = .{
        .units = try store.createDirPathOpen(io, try std.fs.path.join(arena, &.{ partial, units_name }), .{}),
        .libraries = try store.createDirPathOpen(io, try std.fs.path.join(arena, &.{ partial, libraries_name }), .{}),
    };
    defer to.units.close(io);
    defer to.libraries.close(io);
    var entries: std.ArrayList(Entry) = .empty;
    var kept: usize = 0;
    for (selected.units) |unit| {
        keepDirectory(arena, io, from, to, unit.path, if (unit.external) &linked_in_units else &.{}, &entries) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => {
                say("{s} is left out of the set: {s}", .{ unit.path, @errorName(err) });
                continue;
            },
        };
        kept += 1;
    }
    for (selected.sessions) |sessions| keepSessions(arena, io, from, to, sessions, &entries) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => say("the incremental sessions of {s} are left out of the set: {s}", .{ sessions.crate, @errorName(err) }),
    };
    for (shared_files) |name| {
        keepFile(arena, io, from, to.units, name, .clone, &entries) catch |err| if (err == error.OutOfMemory) return err;
    }
    var dir = try store.openDir(io, partial, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = inputs_name, .data = set.description });
    try dir.writeFile(io, .{ .sub_path = manifest_name, .data = try printManifest(arena, entries.items) });
    // The new set replaces one of the same inputs, which holds the same units.
    store.deleteTree(io, set.name) catch {};
    try store.rename(partial, store, set.name, io);
    say("prepared Cargo set {s}: {d} units, {d} files", .{ set.name[0..16], kept, entries.items.len });
    return 0;
}

// ---- Tests ------------------------------------------------------------------------------------------------------

const testing = std.testing;

test "only arguments that select something are part of the key" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const kept = try selection(arena.allocator(), &.{ "-p", "a", "-j16", "--jobs", "4", "--color=always", "--features", "x", "--timings", "--", "-p" });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-p", "a", "--features", "x" }), kept);
}

test "the environment of compilers counts and the place and the noise of a build do not" {
    for ([_][]const u8{ "RUSTFLAGS", "CARGO_PROFILE_DEV_DEBUG", "CC_aarch64_apple_darwin", "PATH", "SDKROOT", "ZRUST_INCREMENTAL" }) |name| {
        try testing.expect(counts(name));
    }
    for ([_][]const u8{ "CARGO_TARGET_DIR", "CARGO_TERM_COLOR", "ZRUST_BACKEND_AUDIT", "HOME", "LIVE", store_env,
        "ZRUST_CRATE_CACHE", "ZRUST_RELOCATE_WORKSPACE" }) |name|
    {
        try testing.expect(!counts(name));
    }
}

test "a miss names the inputs that changed, and keeps their values to itself" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = try describe(arena.allocator(), &.{ .{ .name = "Cargo.lock", .value = "1" }, .{ .name = "$CARGO_TOKEN", .value = "secret" } });
    const b = try describe(arena.allocator(), &.{ .{ .name = "Cargo.lock", .value = "2" }, .{ .name = "$CARGO_TOKEN", .value = "secret" }, .{ .name = "$CC", .value = "gcc" } });
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "Cargo.lock", "$CC" }), try differences(arena.allocator(), a, b));
    try testing.expect(std.mem.indexOf(u8, a, "secret") == null);
}

test "a manifest is read back whole or not at all" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries = [_]Entry{
        .{ .placing = .clone, .size = 1, .hash = @splat(0), .path = "debug/build/a b/1/out/a.d" },
        .{ .placing = .link, .size = 2, .hash = cache.contentsHash("x"), .path = "debug/build/a b/1/out/liba.rlib" },
    };
    const text = try printManifest(arena, &entries);
    try testing.expectEqual(Placing.link, entries[0].placing);
    try testing.expectEqualDeep(@as([]const Entry, &entries), (try parseManifest(arena, text)).?);
    try testing.expect(try parseManifest(arena, text[0 .. text.len - 1]) == null);
    try testing.expect(try parseManifest(arena, text[std.mem.indexOfScalar(u8, text, '\n').? + 1 ..]) == null);
    for ([_][]const u8{ "../x", "/x", "a//b", "a/./b" }) |path| {
        var one = [_]Entry{.{ .placing = .clone, .size = 0, .hash = @splat(0), .path = path }};
        try testing.expect(try parseManifest(arena, try printManifest(arena, &one)) == null);
    }
}

test "the units of a set leave out the program's package but not its build script" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const messages =
        \\{"reason":"compiler-artifact","package_id":"registry+x#libc@1","target":{"kind":["lib"]},"filenames":["/t/z/arm/debug/build/libc/1/out/liblibc.rlib","/t/z/arm/debug/build/libc/1/out/liblibc.rmeta"],"executable":null}
        \\{"reason":"compiler-artifact","package_id":"path+file:///w/app","target":{"kind":["custom-build"]},"filenames":["/t/z/debug/build/app/2/out/build-script-build"],"executable":"/t/z/x"}
        \\{"reason":"build-script-executed","package_id":"path+file:///w/app","out_dir":"/t/z/arm/debug/build/app/3/run/out"}
        \\{"reason":"compiler-artifact","package_id":"path+file:///w/app","target":{"kind":["lib"],"name":"my_app"},"filenames":["/t/z/arm/debug/build/app/4/out/libmy_app.rlib"],"executable":null}
        \\{"reason":"compiler-artifact","package_id":"path+file:///w/app","target":{"kind":["bin"],"name":"my-app"},"filenames":["/t/z/arm/debug/my-app"],"executable":"/t/z/arm/debug/my-app"}
        \\{"reason":"compiler-artifact","package_id":"path+file:///w/app","target":{"kind":["bin"],"name":"tool"},"filenames":["/t/z/arm/debug/tool"],"executable":"/t/z/arm/debug/tool"}
        \\{"reason":"compiler-artifact","package_id":"path+file:///w/util","target":{"kind":["lib"]},"filenames":["/t/z/arm/debug/build/util/5/out/libutil.rlib"],"executable":null}
        \\a line of a macro
        \\{"reason":"build-finished","success":true}
    ;
    const all = try select(arena.allocator(), "/t/z", messages, false);
    var paths: [4][]const u8 = undefined;
    try testing.expectEqual(paths.len, all.units.len);
    for (&paths, all.units) |*path, unit| path.* = unit.path;
    try testing.expectEqualDeep([_][]const u8{ "arm/debug/build/libc/1", "debug/build/app/2", "arm/debug/build/app/3", "arm/debug/build/util/5" }, paths);
    const external = try select(arena.allocator(), "/t/z", messages, true);
    try testing.expectEqual(@as(usize, 1), external.units.len);
    try testing.expect(external.units[0].external);
    // The library and the program of one name are kept once; an edit of `util` is compiled without a session.
    try testing.expectEqualDeep(@as([]const Sessions, &.{
        .{ .directory = "arm/debug/incremental", .crate = "my_app" },
        .{ .directory = "arm/debug/incremental", .crate = "tool" },
    }), all.sessions);
    try testing.expectEqual(@as(usize, 0), external.sessions.len);
}

test "unitOf and profileOf ignore sibling directories that share the namespace prefix" {
    try testing.expectEqual(@as(?[]const u8, null), unitOf("/t/z", "/t/z2/debug/build/app/1/out/libapp.rlib"));
    try testing.expectEqual(@as(?[]const u8, null), profileOf("/t/z", "/t/z2/debug/app"));
    try testing.expectEqual(@as(?[]const u8, null), profileOf("/t/z", "/t/z-other/debug/build/app/1/out/libapp.rlib"));
    try testing.expectEqualStrings("debug/build/app/1", unitOf("/t/z", "/t/z/debug/build/app/1/out/libapp.rlib").?);
    try testing.expectEqualStrings("debug", profileOf("/t/z", "/t/z/debug/app").?);
}
