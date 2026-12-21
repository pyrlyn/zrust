//! Cargo clears a dirty unit's out/ before calling RUSTC. Keep one successful result beside it, where prepared
//! sets can carry it too. Only a complete, checked result can answer Cargo or vouch for a dependency.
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
const ar = @import("jit/macho.zig");
const launcher_head = @import("jit_main.zig").launcher_head;
const metadata_magic = "rust\x00\x00\x00\x0c";
const Header = struct { flags: Digest, environment: Digest, interfaces: Digest, positions: Digest, dependencies: Digest, messages: Digest };
/// Beside a library's metadata: the crates whose spans or expansions it keeps (`shim/src/interface_digest.rs`).
const leaks_extension = ".zrleaks";
const Proof = struct { metadata: Digest, generics: Digest, archive: Digest, dependencies: Digest };

/// The name in the record's folder of the output at `path` in out/. Prepared sets keep one copy of the two.
pub const BlobName = [cache.fingerprint_len * 2 + ".zr".len]u8;
pub fn blobName(path: []const u8) BlobName {
    var name: BlobName = undefined;
    _ = std.fmt.bufPrint(&name, "{x}.zr", .{cache.contentsHash(path)}) catch unreachable;
    return name;
}

/// The crate hash of the metadata inside a library archive: raw, or in the section of an object file around it.
fn embeddedHash(bytes: []const u8) ![16]u8 {
    const archive = try ar.Archive.open(bytes);
    var offset: ?u64 = ar.ar_magic.len;
    while (offset) |at| : (offset = try archive.next(at)) {
        const member = try archive.memberAt(at);
        if (!eql(u8, member.name, "lib.rmeta")) continue;
        const start = std.mem.indexOf(u8, member.bytes, metadata_magic) orelse return error.ArchiveMismatch;
        if (member.bytes.len - start < 40) return error.ArchiveMismatch;
        return member.bytes[start + 24 ..][0..16].*;
    }
    return error.ArchiveMismatch;
}

test "the crate hash in an archive is read from its metadata member" {
    var metadata = metadata_magic.* ++ @as([16]u8, @splat(0)) ++ @as([16]u8, @splat(7));
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try bytes.appendSlice(std.testing.allocator, ar.ar_magic);
    try ar.appendMember(std.testing.allocator, &bytes, "c0.o", "odd");
    // An object file around the metadata, as on macOS.
    try ar.appendMember(std.testing.allocator, &bytes, "lib.rmeta", "\xcf\xfa\xed\xfe header " ++ metadata);
    try std.testing.expectEqual(@as([16]u8, @splat(7)), try embeddedHash(bytes.items));
    metadata[0] = 'R';
    bytes.items.len = 0;
    try bytes.appendSlice(std.testing.allocator, ar.ar_magic);
    try ar.appendMember(std.testing.allocator, &bytes, "lib.rmeta", &metadata);
    try std.testing.expectError(error.ArchiveMismatch, embeddedHash(bytes.items));
    try std.testing.expectError(error.BadArchive, embeddedHash("not an archive"));
}

fn same(a: Digest, b: Digest) bool {
    return eql(u8, &a, &b);
}

fn report(env: *const Env, name: []const u8, reason: []const u8) void {
    if (env.get("ZRUST_REUSE_VERBOSE") != null)
        std.debug.print("zrust-reuse {s} {s}\n", .{ name, reason });
}

// A path to search that Cargo did not add for the crates below can hold a native library the archive takes in,
// and nothing among the inputs tells its contents.
fn foreignSearchPath(args: []const []const u8, i: usize) bool {
    const value = if (eql(u8, args[i], "-L"))
        (if (i + 1 < args.len) args[i + 1] else "")
    else if (starts(u8, args[i], "-L"))
        args[i][2..]
    else
        return false;
    return !starts(u8, value, "dependency=");
}

test "only Cargo's search paths for the crates below keep a unit reusable" {
    try std.testing.expect(foreignSearchPath(&.{ "-L", "/out" }, 0));
    try std.testing.expect(foreignSearchPath(&.{"-L/out"}, 0));
    try std.testing.expect(foreignSearchPath(&.{"-Lall=/out"}, 0));
    try std.testing.expect(foreignSearchPath(&.{ "-L", "native=/out" }, 0));
    try std.testing.expect(foreignSearchPath(&.{"-L"}, 0));
    try std.testing.expect(!foreignSearchPath(&.{ "-L", "dependency=/deps" }, 0));
    try std.testing.expect(!foreignSearchPath(&.{"-Ldependency=/deps"}, 0));
    try std.testing.expect(!foreignSearchPath(&.{ "--crate-name", "c0" }, 0));
}

// Cargo's jobserver descriptors and the benchmark log directory vary per invocation. If read by the program
// itself, refuse the entry in checkSources. All other values, including the tools' namespace, count.
fn transient(name: []const u8) bool {
    return eql(u8, name, "CARGO_MAKEFLAGS") or eql(u8, name, "LIVE") or eql(u8, name, "_");
}

const compact_arg = "-Ccodegen-units=4";
const compact_limit = 32 * 1024;

// Source length is a cold-start hint only. It never substitutes for a reuse proof.
// External modules and generated inputs can hide most of a library behind a tiny root.
fn compactSource(source: []const u8) bool {
    if (source.len == 0 or source.len > compact_limit) return false;
    for ([_][]const u8{ "mod", "include", "macro" }) |marker| {
        if (std.mem.indexOf(u8, source, marker) != null) return false;
    }
    return true;
}

fn dependentSource(args: []const []const u8) ?[]const u8 {
    var source: ?[]const u8 = null;
    var dependent = false;
    for (args, 0..) |arg, i| {
        if (cli.isResponseFile(arg) or eql(u8, arg, "--test")) return null;
        if (eql(u8, arg, "--extern")) {
            if (i + 1 == args.len or !ends(u8, args[i + 1], ".rmeta")) return null;
            dependent = true;
        }
        if (cli.optionAt(args, i)) |opt| {
            if (opt.name == .codegen and (cli.namedValue(opt.value, "codegen-units") != null or
                cli.namedValue(opt.value, "codegen_units") != null)) return null;
        }
        if (!starts(u8, arg, "-") and ends(u8, arg, ".rs")) {
            if (source != null) return null;
            source = arg;
        }
    }
    return if (dependent) source else null;
}

fn smallDependent(arena: std.mem.Allocator, io: std.Io, args: []const []const u8) bool {
    const source = dependentSource(args) orelse return false;
    const bytes = Dir.cwd().readFileAlloc(io, source, arena, .limited(compact_limit + 1)) catch return false;
    return compactSource(bytes);
}

test "the layout hint respects explicit flags, leaves and ambiguous inputs" {
    const lib = [_][]const u8{ "lib.rs", "--extern", "a=liba.rmeta" };
    try std.testing.expectEqualStrings("lib.rs", dependentSource(&lib).?);
    try std.testing.expect(dependentSource(&.{"lib.rs"}) == null);
    try std.testing.expect(dependentSource(&.{ "lib.rs", "--extern", "d=libd.dylib" }) == null);
    for ([_][]const u8{ "-Ccodegen-units=3", "--codegen=codegen_units=2", "@more", "other.rs", "--test" }) |extra| {
        try std.testing.expect(dependentSource(&(lib ++ .{extra})) == null);
    }
    try std.testing.expect(dependentSource(&(lib ++ .{ "-C", "codegen_units=5" })) == null);
    try std.testing.expect(dependentSource(&(lib ++ .{ "--codegen", "codegen-units=6" })) == null);
}

test "large roots and likely generated or modular inputs keep rustc's layout" {
    const input: [compact_limit + 1]u8 = @splat(' ');
    try std.testing.expect(compactSource(input[0..compact_limit]));
    try std.testing.expect(!compactSource(&input));
    for ([_][]const u8{ "", "pub mod child;", "include!(path);", "macro_rules! x {}" }) |source|
        try std.testing.expect(!compactSource(source));
}

/// Whether every span of rustc's JSON messages is in one of `own` or in the toolchain's sources.
fn ownMessages(messages: []const u8, own: std.StringHashMapUnmanaged(void)) bool {
    const key = "\"file_name\":\"";
    var rest = messages;
    while (std.mem.indexOf(u8, rest, key)) |at| {
        rest = rest[at + key.len ..];
        const end = std.mem.indexOfScalar(u8, rest, '"') orelse return false;
        const name = rest[0..end];
        // An escape could hide any name.
        if (std.mem.indexOfScalar(u8, name, '\\') != null) return false;
        if (!starts(u8, name, "/rustc/") and !starts(u8, name, "<") and !own.contains(name)) return false;
        rest = rest[end..];
    }
    return true;
}

test "only messages about the unit's own sources and the toolchain's are replayed" {
    var own: std.StringHashMapUnmanaged(void) = .empty;
    defer own.deinit(std.testing.allocator);
    try own.put(std.testing.allocator, "src/lib.rs", {});
    const warning = "{\"spans\":[{\"file_name\":\"src/lib.rs\"}],\"children\":[{\"spans\":[{\"file_name\":\"/rustc/abc/library/core/src/macros/mod.rs\"}]}]}";
    try std.testing.expect(ownMessages(warning, own));
    try std.testing.expect(ownMessages("{\"rendered\":\"no spans\"}", own));
    try std.testing.expect(ownMessages("{\"file_name\":\"<anon>\"}", own));
    try std.testing.expect(!ownMessages("{\"file_name\":\"../below/src/lib.rs\"}", own));
    try std.testing.expect(!ownMessages("{\"file_name\":\"src/li\\\"b.rs\"}", own));
    try std.testing.expect(!ownMessages("{\"file_name\":\"src/lib.rs", own));
}

const Unit = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const Env,
    args: []const []const u8,
    name: []const u8,
    parent: Dir,
    binary: bool,
    compact: bool,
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
        flags.flag("zrust-reuse-3");
        flags.flag(try Dir.cwd().realPathFileAlloc(io, ".", arena));
        for (args, 0..) |arg, i| {
            flags.flag(arg);
            if (cli.isResponseFile(arg) or starts(u8, arg, "--sysroot") or starts(u8, arg, "--extern=") or
                starts(u8, arg, "-l") or eql(u8, arg, "--test") or eql(u8, arg, "-o") or
                foreignSearchPath(args, i)) return error.Unsupported;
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
        const binary = eql(u8, kind orelse "", "bin");
        if (!binary and !eql(u8, kind orelse "", "lib") and !eql(u8, kind orelse "", "rlib")) return error.Unsupported;
        if (!eql(u8, emit orelse "", if (binary) "dep-info,link" else "dep-info,metadata,link")) return error.Unsupported;
        if (suffix.len > 0 and (suffix[0] != '-' or !incremental.isNamePart(suffix[1..]))) return error.Unsupported;
        const out = dir orelse return error.NoOutput;
        if (!ends(u8, out, "/out") or std.mem.indexOf(u8, out, "/" ++ cargo.target ++ "/debug/build/") == null)
            return error.Unsupported;
        const compact = !binary and cargo.adaptiveLayout(env) and env.get("OUT_DIR") == null and
            incremental.Command.read(args).incremental != null and smallDependent(arena, io, args);
        // A change in layout must miss even when the original Cargo flags are identical.
        if (compact) flags.flag(compact_arg);
        const names = try arena.dupe([]const u8, env.keys());
        std.mem.sort([]const u8, names, {}, sets.lessName);
        var environment = cache.Hasher.init();
        for (names) |key| if (!transient(key)) {
            environment.env(key, env.get(key));
        };
        return .{
            .arena = arena,
            .io = io,
            .env = env,
            .args = args,
            .name = name,
            .binary = binary,
            .compact = compact,
            .flags = flags.final(),
            .environment = environment.final(),
            .stem = try std.mem.concat(arena, u8, &.{ name, suffix }),
            .parent = try Dir.cwd().openDir(io, std.fs.path.dirname(out).?, .{}),
        };
    }

    fn read(u: Unit, dir: Dir, path: []const u8) ![]const u8 {
        return dir.readFileAlloc(u.io, path, u.arena, .limited(limit));
    }

    /// The crate hashes of the crates below, which are in their metadata once Cargo hears of it. Unlike
    /// `dependencies` this takes no lock: a crate above a changed one starts compiling at once, without waiting for
    /// the code of the one below.
    fn interfaces(u: Unit) !Digest {
        var key = cache.Hasher.init();
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            const value = u.args[i + 1];
            const path = value[(std.mem.indexOfScalar(u8, value, '=') orelse return error.UnknownExtern) + 1 ..];
            key.flag(path);
            if (ends(u8, path, ".dylib")) {
                key.external(path, try sets.hashFile(u.io, .cwd(), path));
                continue;
            }
            if (!ends(u8, path, ".rmeta") and !ends(u8, path, ".rlib")) return error.UnknownExtern;
            const out = std.fs.path.dirname(path) orelse return error.UnknownExtern;
            const meta = try u.read(.cwd(), try std.fmt.allocPrint(u.arena, "{s}/{s}.rmeta", .{ out, std.fs.path.stem(path) }));
            if (meta.len < 40) return error.MetadataMismatch;
            key.flag(meta[24..40]);
        }
        return key.final();
    }

    fn dependencies(u: Unit) !Digest {
        var key = cache.Hasher.init();
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            const value = u.args[i + 1];
            const path = value[(std.mem.indexOfScalar(u8, value, '=') orelse return error.UnknownExtern) + 1 ..];
            if (ends(u8, path, ".dylib")) {
                key.external(path, try sets.hashFile(u.io, .cwd(), path));
                continue;
            }
            if (!ends(u8, path, ".rmeta") and !ends(u8, path, ".rlib")) return error.UnknownExtern;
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
            if (ends(u8, path, ".rlib") and !same(try sets.hashFile(u.io, .cwd(), path), proof.archive)) return error.ArchiveMismatch;
            // A grandchild can use a generic instantiated by a transitive dependency.
            key.flag(meta[24..40]);
            key.external(path, proof.generics);
            key.external(path, proof.dependencies);
        }
        return key.final();
    }

    /// The sources of the first rule of a dep-info file.
    fn sourceFiles(u: Unit, data: []const u8) !std.StringHashMapUnmanaged(void) {
        var lines = std.mem.splitScalar(u8, data, '\n');
        const rule = lines.next() orelse return error.NoSources;
        const at = std.mem.indexOf(u8, rule, ": ") orelse return error.NoSources;
        var files = std.mem.tokenizeScalar(u8, rule[at + 2 ..], ' ');
        var found: std.StringHashMapUnmanaged(void) = .empty;
        while (files.next()) |file| try found.put(u.arena, file, {});
        if (found.count() == 0) return error.NoSources;
        return found;
    }

    // Check the hashes rustc actually read. Rehashing only after compilation could bless a concurrent source edit.
    fn checkSources(u: Unit, data: []const u8) !void {
        var missing = try u.sourceFiles(data);
        var lines = std.mem.splitScalar(u8, data, '\n');
        _ = lines.next();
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

    /// A crate below keeps its hash when only its lines move. A message that points into it would be replayed with
    /// the old lines, so only messages about this unit's own sources and the toolchain's are kept.
    fn checkMessages(u: Unit, messages: []const u8, dep_info: []const u8) !void {
        const own = try u.sourceFiles(dep_info);
        if (!ownMessages(messages, own)) return error.ForeignMessage;
    }

    /// The metadata of the crates whose spans or expansions this one keeps, by all their bytes: their crate hash
    /// stays when only their lines move.
    fn positions(u: Unit, list: ?[]const u8) !Digest {
        var key = cache.Hasher.init();
        var lines = std.mem.tokenizeScalar(u8, list orelse return key.final(), '\n');
        while (lines.next()) |path| {
            if (eql(u8, path, "?")) return error.UnknownLeak;
            key.external(path, try sets.hashFile(u.io, .cwd(), path));
        }
        return key.final();
    }

    fn leaksName(u: Unit) ![]const u8 {
        return std.fmt.allocPrint(u.arena, "lib{s}" ++ leaks_extension, .{u.stem});
    }

    /// The crates above take the crate hash from the `.rmeta` and the code from the `.rlib`, so both must come from
    /// one publication of the hash.
    fn checkArchive(u: Unit, out: Dir, base: []const u8) !void {
        const meta = try u.read(out, try std.mem.concat(u.arena, u8, &.{ base, ".rmeta" }));
        if (meta.len < 40 or !starts(u8, meta, metadata_magic)) return error.MetadataMismatch;
        const file = try out.openFile(u.io, try std.mem.concat(u.arena, u8, &.{ base, ".rlib" }), .{});
        defer file.close(u.io);
        const size = try file.length(u.io);
        if (size == 0) return error.ArchiveMismatch;
        const bytes = try std.posix.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, file.handle, 0);
        defer std.posix.munmap(bytes);
        if (!eql(u8, &try embeddedHash(bytes), meta[24..40])) return error.ArchiveMismatch;
    }

    fn save(u: Unit, messages: []const u8) !void {
        const deps = try u.dependencies();
        var out = try u.parent.openDir(u.io, "out", .{ .iterate = true });
        defer out.close(u.io);
        const dep = try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem});
        const dep_info = try u.read(out, dep);
        try u.checkSources(dep_info);
        try u.checkMessages(messages, dep_info);
        // A library without the list was not compiled by a shim that knows what it keeps.
        const leaks: ?[]const u8 = if (u.binary) null else u.read(out, try u.leaksName()) catch return error.NoLeakList;
        // A launcher loads the libraries below when the program starts. A linked program would keep their old code.
        if (u.binary and !starts(u8, u.read(out, u.stem) catch "", launcher_head)) return error.NotLauncher;
        if (!u.binary) {
            const base = try std.fmt.allocPrint(u.arena, "lib{s}", .{u.stem});
            const list = try u.read(out, try std.mem.concat(u.arena, u8, &.{ base, ".zrgenerics" }));
            if (!ends(u8, list, list_version)) return error.GenericListMismatch;
            try u.checkArchive(out, base);
            const proof = Proof{
                .metadata = try sets.hashFile(u.io, out, try std.mem.concat(u.arena, u8, &.{ base, ".rmeta" })),
                .generics = cache.contentsHash(list),
                .archive = try sets.hashFile(u.io, out, try std.mem.concat(u.arena, u8, &.{ base, ".rlib" })),
                .dependencies = deps,
            };
            const bytes = std.mem.toBytes(proof);
            try out.writeFile(u.io, .{ .sub_path = proof_name, .data = &(cache.contentsHash(&bytes) ++ bytes) });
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
        const header = Header{
            .flags = u.flags,
            .environment = u.environment,
            .interfaces = try u.interfaces(),
            .positions = try u.positions(leaks),
            .dependencies = deps,
            .messages = cache.contentsHash(messages),
        };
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
        if (!same(header.interfaces, try u.interfaces())) return error.DependencyChanged;
        const leaks: ?[]const u8 = if (u.binary) null else try u.read(store, &blobName(try u.leaksName()));
        if (!same(header.positions, try u.positions(leaks))) return error.PositionsChanged;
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
        if (!same(header.dependencies, try u.dependencies())) return error.DependencyChanged;
        try u.parent.rename(stage, u.parent, "out", u.io);
        return messages;
    }
};

pub fn run(init: std.process.Init, args: []const []const u8, argv: []const []const u8, env: *const Env) !?u8 {
    const native = cargo.nativeDevUnit(args, env) orelse return null;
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
    if (u.restore()) |messages| {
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

    // Forward immediately so T52 still pipelines cold misses. A long diagnostic stream only disables recording.
    const command = if (u.compact)
        try std.mem.concat(u.arena, []const u8, &.{ argv, &.{compact_arg} })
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
