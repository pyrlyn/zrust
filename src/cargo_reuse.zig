//! Cargo clears a dirty unit's out/ before calling RUSTC. Keep one successful result beside it so
//! a direct dependent can restore it. Only a successful leaf vouches for inputs. Binaries, host tools,
//! build-script outputs and libraries with unproven externs always go through rustc.
const std = @import("std");
const cli = @import("rustc_args.zig");
const cache = @import("frontend_cache.zig");
const sets = @import("cargo_set.zig");
const incremental = @import("incremental.zig");
const cargo = @import("cargo.zig");
const Dir = std.Io.Dir;
const File = std.Io.File;
const Env = std.process.Environ.Map;
const Digest = cache.Fingerprint;
const eql = std.mem.eql;
const ends = std.mem.endsWith;
const starts = std.mem.startsWith;
const limit = 16 * 1024 * 1024;
pub const folder = "zrust-reuse";
const lock_name = "zrust-reuse.lock";
const proof_name = "zrust-interface";
const list_version = "zrust-generics-1";
const Dependencies = struct { interfaces: Digest, complete: Digest };
const Header = struct { flags: Digest, environment: Digest, dependencies: Dependencies, messages: Digest };
const Proof = struct { metadata: Digest, generics: Digest, flags: Digest, environment: Digest };

pub const BlobName = [cache.fingerprint_len * 2 + ".zr".len]u8;

pub fn blobName(path: []const u8) BlobName {
    return std.fmt.bytesToHex(cache.contentsHash(path), .lower) ++ ".zr".*;
}

fn same(a: Digest, b: Digest) bool {
    return eql(u8, &a, &b);
}

fn report(env: *const Env, name: []const u8, reason: []const u8) void {
    if (env.get("ZRUST_REUSE_VERBOSE") != null)
        std.debug.print("zrust-reuse {s} {s}\n", .{ name, reason });
}

// Cargo's jobserver descriptors and the benchmark log directory vary per invocation. If read by the program
// itself, refuse the entry in checkSources. All other values, including the tools' namespace, count.
fn transient(name: []const u8) bool {
    return eql(u8, name, "CARGO_MAKEFLAGS") or eql(u8, name, "LIVE") or eql(u8, name, "_");
}

const Unit = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    name: []const u8,
    parent: Dir,
    leaf: bool,
    stem: []const u8,
    flags: Digest,
    environment: Digest,

    fn init(init_data: std.process.Init, args: []const []const u8, env: *const Env, name: []const u8) !Unit {
        const arena = init_data.arena.allocator();
        const io = init_data.io;
        if (eql(u8, env.get("ZRUST_REUSE_TOOLS") orelse "", "")) return error.UnknownToolchain;
        if (!incremental.isNamePart(name) or env.get("ZRUST_GENERICS_IN_METADATA") != null) return error.Unsupported;
        var dir: ?[]const u8 = null;
        var kind: ?[]const u8 = null;
        var emit: ?[]const u8 = null;
        var suffix: []const u8 = "";
        var flags = cache.Hasher.init();
        flags.flag("zrust-leaf-reuse-2");
        var leaf = true;
        if (env.get("OUT_DIR") != null) return error.BuildScript;
        flags.flag(try Dir.cwd().realPathFileAlloc(io, ".", arena));
        for (args, 0..) |arg, i| {
            flags.flag(arg);
            if (eql(u8, arg, "--extern")) {
                if (i + 1 == args.len or !ends(u8, args[i + 1], ".rmeta")) return error.UnknownExtern;
                leaf = false;
            }
            if (starts(u8, arg, "-Zbinary-dep-depinfo") or starts(u8, arg, "-Zcodegen-backend") or
                starts(u8, arg, "--print") or starts(u8, arg, "--remap-path-prefix")) return error.Unsupported;
            if (cli.isResponseFile(arg) or starts(u8, arg, "--sysroot") or starts(u8, arg, "--extern=") or
                starts(u8, arg, "-l") or eql(u8, arg, "--test") or eql(u8, arg, "-o") or
                starts(u8, arg, "native=") or starts(u8, arg, "-Lnative")) return error.Unsupported;
            const opt = cli.optionAt(args, i) orelse continue;
            switch (opt.name) {
                .out_dir => dir = opt.value,
                .crate_type => {
                    if (kind != null) return error.MultipleOutputs;
                    kind = opt.value;
                },
                .emit => {
                    if (emit != null) return error.MultipleOutputs;
                    emit = opt.value;
                },
                .codegen => suffix = cli.namedValue(opt.value, "extra-filename") orelse suffix,
                else => {},
            }
        }
        const crate = kind orelse return error.Unsupported;
        if (!eql(u8, crate, "lib") and !eql(u8, crate, "rlib")) return error.Unsupported;
        if (!eql(u8, emit orelse "", "dep-info,metadata,link")) return error.Unsupported;
        if (suffix.len > 0 and (suffix[0] != '-' or !incremental.isNamePart(suffix[1..]))) return error.Unsupported;
        const out = dir orelse return error.NoOutput;
        if (!ends(u8, out, "/out") or std.mem.indexOf(u8, out, "/" ++ cargo.target ++ "/debug/build/") == null)
            return error.Unsupported;
        const names = try arena.dupe([]const u8, env.keys());
        std.mem.sort([]const u8, names, {}, sets.lessName);
        var environment = cache.Hasher.init();
        for (names) |key| if (!transient(key)) {
            environment.env(key, env.get(key));
        };
        return .{
            .arena = arena,
            .io = io,
            .args = args,
            .name = name,
            .leaf = leaf,
            .flags = flags.final(),
            .environment = environment.final(),
            .stem = try std.mem.concat(arena, u8, &.{ name, suffix }),
            .parent = try Dir.cwd().openDir(io, std.fs.path.dirname(out).?, .{}),
        };
    }

    fn read(u: Unit, dir: Dir, path: []const u8) ![]const u8 {
        return dir.readFileAlloc(u.io, path, u.arena, .limited(limit));
    }

    // A changed crate hash is enough to rule a hit out as soon as Cargo sees
    // metadata. A match here never authorizes reuse. Reopen under the producer
    // lock below and require the final proof and generic list in that case.
    fn interfaces(u: Unit) !Digest {
        var key = cache.Hasher.init();
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            const path = try externPath(u.args[i + 1]);
            const file = try Dir.cwd().openFile(u.io, path, .{});
            defer file.close(u.io);
            var meta: [40]u8 = undefined;
            if (try file.readPositionalAll(u.io, &meta, 0) != meta.len) return error.MetadataMismatch;
            key.flag(meta[24..40]);
        }
        return key.final();
    }

    fn externPath(value: []const u8) ![]const u8 {
        return value[(std.mem.indexOfScalar(u8, value, '=') orelse return error.UnknownExtern) + 1 ..];
    }

    fn dependencies(u: Unit) !Dependencies {
        var hashes = cache.Hasher.init();
        var key = cache.Hasher.init();
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            const path = try externPath(u.args[i + 1]);
            const out = std.fs.path.dirname(path) orelse return error.UnknownExtern;
            if (!ends(u8, out, "/out")) return error.UnknownExtern;
            var parent = try Dir.cwd().openDir(u.io, std.fs.path.dirname(out).?, .{});
            defer parent.close(u.io);
            // The metadata notification can arrive before T52 or even before a late compilation failure.
            const lock = try parent.openFile(u.io, lock_name, .{ .lock = .shared });
            defer lock.close(u.io);
            const data = try u.read(parent, "out/" ++ proof_name);
            if (data.len != @sizeOf(Proof) + 32 or !same(cache.contentsHash(data[32..]), data[0..32].*)) return error.BadProof;
            const proof = std.mem.bytesToValue(Proof, data[32..]);
            const base = std.fs.path.stem(path);
            const meta = try u.read(parent, try std.fmt.allocPrint(u.arena, "out/{s}.rmeta", .{base}));
            if (!same(cache.contentsHash(meta), proof.metadata) or meta.len < 40 or !starts(u8, meta, "rust\x00\x00\x00\x0c"))
                return error.MetadataMismatch;
            const list = try u.read(parent, try std.fmt.allocPrint(u.arena, "out/{s}.zrgenerics", .{base}));
            if (!ends(u8, list, list_version) or !same(cache.contentsHash(list), proof.generics)) return error.GenericListMismatch;
            // Only a leaf publishes this proof. Its generic list follows the metadata and can change independently.
            hashes.flag(meta[24..40]);
            key.flag(meta[24..40]);
            key.external(path, proof.generics);
            key.external(path, proof.flags);
            key.external(path, proof.environment);
        }
        return .{ .interfaces = hashes.final(), .complete = key.final() };
    }

    // Check the hashes rustc actually read. Rehashing only after compilation could bless a concurrent source edit.
    fn checkSources(u: Unit, data: []const u8) !void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        const rule = lines.next() orelse return error.NoSources;
        const at = std.mem.indexOf(u8, rule, ": ") orelse return error.NoSources;
        var files = std.mem.tokenizeScalar(u8, rule[at + 2 ..], ' ');
        var missing: std.StringHashMapUnmanaged(void) = .empty;
        while (files.next()) |file| try missing.put(u.arena, file, {});
        // Multi-file units can acquire a new implicit module without touching any old input.
        if (missing.count() != 1) return error.UnsupportedSources;
        while (lines.next()) |line| {
            if (starts(u8, line, "# env-dep:")) {
                var fields = std.mem.splitScalar(u8, line["# env-dep:".len..], '=');
                if (transient(fields.next().?)) return error.VolatileInput;
            }
            const prefix = "# checksum:blake3=";
            if (!starts(u8, line, prefix)) continue;
            var parts = std.mem.splitScalar(u8, line[prefix.len..], ' ');
            const hex = parts.next().?;
            _ = parts.next() orelse return error.BadChecksum;
            const file = parts.rest();
            if (!missing.remove(file) or hex.len != 64) return error.UnknownSource;
            var expected: Digest = undefined;
            _ = try std.fmt.hexToBytes(&expected, hex);
            if (!same(try sets.hashFile(u.io, .cwd(), file), expected)) return error.SourceChanged;
        }
        if (missing.count() != 0) return error.MissingChecksums;
    }

    fn save(u: Unit, messages: []const u8) !void {
        const deps = try u.dependencies();
        var out = try u.parent.openDir(u.io, "out", .{ .iterate = true });
        defer out.close(u.io);
        const dep = try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem});
        try u.checkSources(try u.read(out, dep));
        if (u.leaf) {
            const base = try std.fmt.allocPrint(u.arena, "lib{s}", .{u.stem});
            const list = try u.read(out, try std.mem.concat(u.arena, u8, &.{ base, ".zrgenerics" }));
            if (!ends(u8, list, list_version)) return error.GenericListMismatch;
            const proof = Proof{
                .metadata = try sets.hashFile(u.io, out, try std.mem.concat(u.arena, u8, &.{ base, ".rmeta" })),
                .generics = cache.contentsHash(list),
                .flags = u.flags,
                .environment = u.environment,
            };
            const bytes = std.mem.toBytes(proof);
            return out.writeFile(u.io, .{ .sub_path = proof_name, .data = &(cache.contentsHash(&bytes) ++ bytes) });
        }
        try u.parent.deleteTree(u.io, folder);
        var store = try u.parent.createDirPathOpen(u.io, folder, .{});
        defer store.close(u.io);
        var entries: std.ArrayList(sets.Entry) = .empty;
        var walker = try out.walk(u.arena);
        defer walker.deinit();
        while (try walker.next(u.io)) |item| {
            if (item.kind == .directory) continue;
            if (item.kind != .file or std.mem.indexOfScalar(u8, item.path, '\n') != null) return error.UnknownOutput;
            if (ends(u8, item.path, ".rcgu.o") and std.fs.path.dirname(item.path) == null) continue;
            const path = try u.arena.dupe(u8, item.path);
            const blob = blobName(path);
            try out.hardLink(path, store, &blob, u.io, .{});
            try entries.append(u.arena, .{ .path = path, .placing = .link, .size = (try out.statFile(u.io, path, .{})).size, .hash = try sets.hashFile(u.io, store, &blob) });
        }
        try store.writeFile(u.io, .{ .sub_path = "stderr", .data = messages });
        const header = Header{ .flags = u.flags, .environment = u.environment, .dependencies = deps, .messages = cache.contentsHash(messages) };
        const body = try std.mem.concat(u.arena, u8, &.{ std.mem.asBytes(&header), try sets.printManifest(u.arena, entries.items) });
        try store.writeFile(u.io, .{ .sub_path = "record", .data = try std.mem.concat(u.arena, u8, &.{ &cache.contentsHash(body), body }) });
    }

    fn restore(u: Unit) ![]const u8 {
        var store = u.parent.openDir(u.io, folder, .{}) catch return error.NoRecord;
        defer store.close(u.io);
        const record = try u.read(store, "record");
        if (record.len < 32 + @sizeOf(Header) or !same(record[0..32].*, cache.contentsHash(record[32..]))) return error.BadRecord;
        const header = std.mem.bytesToValue(Header, record[32..][0..@sizeOf(Header)]);
        if (!same(header.flags, u.flags)) return error.FlagsChanged;
        if (!same(header.environment, u.environment)) return error.EnvironmentChanged;
        // An API miss should not stage or read any cached object.
        if (!same(header.dependencies.interfaces, try u.interfaces())) return error.InterfaceChanged;
        if (!same(header.dependencies.complete, (try u.dependencies()).complete)) return error.DependencyChanged;
        const entries = try sets.parseManifest(u.arena, record[32 + @sizeOf(Header) ..]) orelse return error.BadRecord;
        const messages = try u.read(store, "stderr");
        if (!same(header.messages, cache.contentsHash(messages))) return error.BadMessages;
        const stage = "zrust-stage";
        try u.parent.deleteTree(u.io, stage);
        var dest = try u.parent.createDirPathOpen(u.io, stage, .{});
        defer dest.close(u.io);
        errdefer u.parent.deleteTree(u.io, stage) catch {};
        for (entries) |entry| {
            if (std.fs.path.dirname(entry.path)) |dir| try dest.createDirPath(u.io, dir);
            try store.hardLink(&blobName(entry.path), dest, entry.path, u.io, .{});
            if (!same(entry.hash, try sets.hashFile(u.io, dest, entry.path))) return error.DamagedOutput;
        }
        try u.checkSources(try u.read(dest, try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem})));
        try u.parent.rename(stage, u.parent, "out", u.io);
        return messages;
    }
};

// A miss in a wide graph can schedule many small libraries together.
// Limit the number of loose objects for this experiment, keeping any
// layout specifically requested by the compiler caller.
fn compact(args: []const []const u8) bool {
    for (args, 0..) |arg, i| {
        if (cli.isResponseFile(arg)) return false;
        const opt = cli.optionAt(args, i) orelse continue;
        if (opt.name == .codegen and (cli.namedValue(opt.value, "codegen-units") != null or
            cli.namedValue(opt.value, "codegen_units") != null)) return false;
    }
    return true;
}

test "reuse respects explicit codegen unit counts" {
    try std.testing.expect(compact(&.{"--crate-type=rlib"}));
    try std.testing.expect(!compact(&.{"-Ccodegen-units=12"}));
    try std.testing.expect(!compact(&.{ "--codegen", "codegen_units=16" }));
    try std.testing.expect(!compact(&.{"@args"}));
}

pub fn run(init: std.process.Init, args: []const []const u8, argv: []const []const u8, env: *Env) !?u8 {
    const native = cargo.nativeDevUnit(args, env) orelse return null;
    if (native.executable or native.incremental == null) return null;
    const u = Unit.init(init, args, env, native.crate) catch |err| {
        report(env, native.crate, @errorName(err));
        return null;
    };
    defer u.parent.close(u.io);
    const lock = u.parent.createFile(u.io, lock_name, .{ .truncate = false, .lock = .exclusive }) catch |err| {
        report(env, u.name, @errorName(err));
        return null;
    };
    defer lock.close(u.io);
    if (u.leaf) {
        try env.put("ZRUST_BODY_LEAF", "1");
    } else if (u.restore()) |messages| {
        report(env, u.name, "hit");
        // Backend audit lines describe live processes. Replay rustc diagnostics and artifact notifications only.
        var lines = std.mem.tokenizeScalar(u8, messages, '\n');
        while (lines.next()) |line| {
            if (starts(u8, line, "zrust-backend-audit-v1:")) continue;
            try File.stderr().writeStreamingAll(u.io, line);
            try File.stderr().writeStreamingAll(u.io, "\n");
        }
        return 0;
    } else |err| report(env, u.name, @errorName(err));

    // A dependent's own output cannot become a leaf proof, including after an interrupted build.
    u.parent.deleteFile(u.io, "out/" ++ proof_name) catch |err| if (err != error.FileNotFound) return null;
    // Forward immediately so T52 still pipelines cold misses. A long diagnostic stream only disables recording.
    const command = if (!u.leaf and eql(u8, env.get("ZRUST_REUSE_COMPACT") orelse "", "1") and compact(args))
        try std.mem.concat(u.arena, []const u8, &.{ argv, &.{"-Ccodegen-units=4"} })
    else
        argv;
    var child = std.process.spawn(u.io, .{ .argv = command, .environ_map = env, .stderr = .pipe }) catch |err| {
        report(env, u.name, @errorName(err));
        return null;
    };
    defer child.kill(u.io);
    var messages: std.ArrayList(u8) = .empty;
    var buffer: [16384]u8 = undefined;
    while (true) {
        const n = child.stderr.?.readStreaming(u.io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        try File.stderr().writeStreamingAll(u.io, buffer[0..n]);
        if (messages.items.len <= limit) try messages.appendSlice(u.arena, buffer[0..n]);
    }
    const term = try child.wait(u.io);
    if (term != .exited) return 1;
    if (term.exited == 0 and messages.items.len <= limit) {
        u.save(messages.items) catch |err| report(env, u.name, @errorName(err));
    }
    return term.exited;
}
