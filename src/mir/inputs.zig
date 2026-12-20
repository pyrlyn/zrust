//! A rustc dep-info file is evidence about a successful analysis, never
//! authority to skip one. Retain only names and digests and check them again
//! in Cargo's actual working directory and environment on every lookup.
const std = @import("std");
const Fence = @import("fence.zig").Fence;
const Memo = @import("digests.zig").Memo;
const cache = @import("../frontend_cache.zig");
const cli = @import("../rustc_args.zig");
const Stamp = @import("../object_cache.zig").Stamp;
const hashFile = @import("../cargo_set.zig").hashFile;
const lessThan = @import("adapter_key.zig").lessThan;
const Dir = std.Io.Dir;
const Path = std.fs.path;
const Bytes = []const u8;
const Fingerprint = cache.Fingerprint;
const starts = std.mem.startsWith;
const ends = std.mem.endsWith;
const eql = std.mem.eql;

pub const Command = struct {
    root: Bytes,
    dep_info: Bytes,
    files: []const Bytes,
    dirs: []const Bytes,

    // Only accept the pinned Cargo command shapes. In particular a proc macro
    // can read arbitrary files without telling rustc, and @files hide options.
    pub fn parse(arena: std.mem.Allocator, argv: []const Bytes) !Command {
        var name: ?Bytes = null;
        var extra: ?Bytes = null;
        var out: ?Bytes = null;
        var root: ?Bytes = null;
        var checksum = false;
        var files: std.ArrayList(Bytes) = .empty;
        var dirs: std.ArrayList(Bytes) = .empty;
        var i: usize = 1;
        while (i < argv.len) {
            const arg = argv[i];
            if (cli.isResponseFile(arg)) return error.UntrackedInput;
            if (cli.optionAt(argv, i)) |opt| {
                const v = opt.value;
                if (opt.args == 2 and cli.isResponseFile(v)) return error.UntrackedInput;
                switch (opt.name) {
                    .crate_name => name = v,
                    .out_dir => out = v,
                    .target => if (!eql(u8, v, @import("../cargo.zig").target)) return error.UntrackedInput,
                    .crate_type => if (!eql(u8, v, "lib") and !eql(u8, v, "rlib")) return error.UntrackedInput,
                    .emit => if (!eql(u8, v, "dep-info,metadata,link")) return error.UntrackedInput,
                    .unstable => {
                        if (eql(u8, v, "checksum-hash-algorithm=blake3")) {
                            checksum = true;
                        } else if (!eql(u8, v, "embed-metadata=no") and !eql(u8, v, "inline-mir=no") and
                            !starts(u8, v, "codegen-backend=")) return error.UntrackedInput;
                    },
                    .codegen => {
                        if (cli.namedValue(v, "extra-filename")) |suffix| extra = suffix;
                        const option = v[0 .. std.mem.indexOfScalar(u8, v, '=') orelse v.len];
                        for ([_]Bytes{ "metadata", "extra-filename", "embed-bitcode", "debuginfo", "split-debuginfo", "opt-level", "debug-assertions", "overflow-checks", "panic", "codegen-units", "linker", "target-cpu", "target-feature", "strip" }) |known| {
                            if (eql(u8, option, known)) break;
                        } else return error.UntrackedInput;
                    },
                }
                i += opt.args;
                continue;
            }
            i += 1;
            if (eql(u8, arg, "--extern") or eql(u8, arg, "-L") or eql(u8, arg, "--cfg") or eql(u8, arg, "--check-cfg") or
                eql(u8, arg, "--cap-lints") or eql(u8, arg, "-A") or eql(u8, arg, "-W") or eql(u8, arg, "-D"))
            {
                if (i == argv.len) return error.UntrackedInput;
                const v = argv[i];
                if (cli.isResponseFile(v)) return error.UntrackedInput;
                i += 1;
                if (eql(u8, arg, "--extern")) {
                    const split = std.mem.indexOfScalar(u8, v, '=') orelse return error.UntrackedInput;
                    const file = v[split + 1 ..];
                    if (!ends(u8, file, ".rmeta") and !ends(u8, file, ".rlib")) return error.UntrackedInput;
                    try files.append(arena, file);
                } else if (eql(u8, arg, "-L")) {
                    try dirs.append(arena, cli.namedValue(v, "dependency") orelse return error.UntrackedInput);
                }
            } else if (!starts(u8, arg, "-") and ends(u8, arg, ".rs") and root == null) {
                root = arg;
            } else {
                for ([_]Bytes{ "--edition=", "--error-format=", "--json=", "--cfg=", "--check-cfg=", "--warn=", "--allow=", "--deny=", "--forbid=", "--force-warn=", "--cap-lints=", "-A", "-W", "-D" }) |prefix| {
                    if (starts(u8, arg, prefix)) break;
                } else return error.UntrackedInput;
            }
        }
        if (!checksum) return error.UntrackedInput;
        const dep = try std.fmt.allocPrint(arena, "{s}{s}.d", .{ name orelse return error.UntrackedInput, extra orelse return error.UntrackedInput });
        return .{ .root = root orelse return error.UntrackedInput, .dep_info = try Path.join(arena, &.{ out orelse return error.UntrackedInput, dep }), .files = files.items, .dirs = dirs.items };
    }

    // Cargo may partition the search path by package or use one deps
    // directory. Include changes to the transitive search set in either layout.
    fn searchSet(self: Command, arena: std.mem.Allocator, io: std.Io) ![]Bytes {
        var files: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (self.files) |file| try files.put(arena, file, {});
        for (self.dirs) |path| {
            const dir = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            defer dir.close(io);
            var it = dir.iterate();
            while (try it.next(io)) |entry| {
                if (ends(u8, entry.name, ".dylib")) return error.UntrackedInput;
                if (!ends(u8, entry.name, ".rmeta") and !ends(u8, entry.name, ".rlib")) continue;
                const file = try Path.join(arena, &.{ path, entry.name });
                try files.put(arena, file, {});
            }
        }
        return files.keys();
    }

    // Cargo pipelines the root behind metadata, before some archives in -L
    // have arrived. Give those producers one shared, bounded head start.
    // Timing is only a hint. Always rescan and compare the full content
    // fingerprints, including on timeout or if an archive is replaced.
    pub fn initialDependencies(self: Command, arena: std.mem.Allocator, io: std.Io) !Fingerprint {
        const paths = try self.searchSet(arena, io);
        const begin = std.Io.Timestamp.now(io, .awake);
        const now = std.Io.Timestamp.now(io, .real).nanoseconds;
        var waited = false;
        for (paths) |path| {
            if (!ends(u8, path, ".rmeta")) continue;
            const meta = Stamp.of(io, path) orelse return error.UntrackedInput;
            if (meta.settled(now)) continue;
            const archive = try std.mem.concat(arena, u8, &.{ path[0 .. path.len - ".rmeta".len], ".rlib" });
            while (begin.durationTo(.now(io, .awake)).toNanoseconds() < std.time.ns_per_s) {
                if (Stamp.of(io, archive)) |lib| {
                    if (lib.ctime_ns >= meta.ctime_ns and lib.size != 0) break;
                }
                waited = true;
                try std.Io.sleep(io, .fromMilliseconds(5), .awake);
            }
        }
        return if (waited) self.dependencies(arena, io) else fingerprint(paths, io, null, null);
    }

    // Freeze only the set we checked. A file can appear and disappear
    // between the initial and final scans of the original search paths.
    pub fn verifiedSearch(self: Command, arena: std.mem.Allocator, io: std.Io, expected: Fingerprint) ![]Bytes {
        const paths = try self.searchSet(arena, io);
        if (!eql(u8, &try fingerprint(paths, io, null, null), &expected)) return error.ChangedInputs;
        return paths;
    }

    pub fn dependencies(self: Command, arena: std.mem.Allocator, io: std.Io) !Fingerprint {
        return self.dependenciesSince(arena, io, null);
    }

    pub fn dependenciesSince(self: Command, arena: std.mem.Allocator, io: std.Io, started: ?i96) !Fingerprint {
        return self.dependenciesWithMemo(arena, io, started, null);
    }

    pub fn dependenciesWithMemo(self: Command, arena: std.mem.Allocator, io: std.Io, started: ?i96, memo: ?*Memo) !Fingerprint {
        return fingerprint(try self.searchSet(arena, io), io, started, memo);
    }

    fn fingerprint(paths: []Bytes, io: std.Io, started: ?i96, memo: ?*Memo) !Fingerprint {
        var hash = cache.Hasher.init();
        std.mem.sort(Bytes, paths, {}, lessThan);
        for (paths) |file| {
            const stamp = Stamp.of(io, file) orelse return error.UntrackedInput;
            if (started) |ns| if (stamp.ctime_ns >= ns) return error.ChangedInputs;
            hash.external(file, try Memo.digest(memo, io, file, stamp));
        }
        return hash.final();
    }

    // Require complete coverage, including include! and include_bytes!.
    // Never persist raw env! values in a reusable entry.
    pub fn manifest(self: Command, init: std.process.Init) !Bytes {
        return readManifest(init, self.dep_info, self.root);
    }
};

pub fn readManifest(init: std.process.Init, dep_info: Bytes, root: Bytes) !Bytes {
    const arena = init.arena.allocator();
    _ = Stamp.of(init.io, dep_info) orelse return error.UntrackedInput;
    const info = try Dir.cwd().readFileAlloc(init.io, dep_info, arena, .limited(1024 * 1024));
    var targets: std.StringHashMapUnmanaged(void) = .empty;
    var result: std.ArrayList(u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, info, '\n');
    var has_root = false;
    while (lines.next()) |line| {
        const env_prefix = "# env-dep:";
        const sum_prefix = "# checksum:blake3=";
        if (starts(u8, line, env_prefix)) {
            const pair = line[env_prefix.len..];
            if (std.mem.indexOfScalar(u8, pair, '\\') != null) return error.UntrackedInput;
            const split = std.mem.indexOfScalar(u8, pair, '=');
            const name = pair[0 .. split orelse pair.len];
            const value = if (split) |at| pair[at + 1 ..] else null;
            try result.print(arena, "e{x} {s}\n", .{ envHash(name, value), name });
        } else if (starts(u8, line, sum_prefix)) {
            var fields = std.mem.splitScalar(u8, line[sum_prefix.len..], ' ');
            const digest = fields.first();
            const len = fields.next() orelse return error.UntrackedInput;
            const path = fields.rest();
            if (digest.len != 64 or !starts(u8, len, "file_len:") or !targets.remove(path)) return error.UntrackedInput;
            try result.print(arena, "s{s} {s}\n", .{ digest, path });
            if (eql(u8, path, root)) has_root = true;
        } else if (ends(u8, line, ":")) {
            if (std.mem.indexOfScalar(u8, line, '\\') != null) return error.UntrackedInput;
            try targets.put(arena, line[0 .. line.len - 1], {});
        } else if (std.mem.indexOf(u8, line, ": ") == null) return error.UntrackedInput;
    }
    if (!has_root or targets.count() != 0) return error.UntrackedInput;
    return result.items;
}

fn envHash(name: Bytes, value: ?Bytes) Fingerprint {
    var hash = cache.Hasher.init();
    hash.env(name, value);
    return hash.final();
}

// A new sibling can turn a formerly valid mod foo; into E0761 even if
// every previously read file is byte-identical.
fn ambiguous(arena: std.mem.Allocator, io: std.Io, path: Bytes, fence: ?*Fence) !bool {
    if (!ends(u8, path, ".rs")) return false;
    if (try exists(fence, io, try std.mem.concat(arena, u8, &.{ path[0 .. path.len - 3], "/mod.rs" }))) return true;
    if (!ends(u8, path, "/mod.rs")) return false;
    return exists(fence, io, try std.mem.concat(arena, u8, &.{ path[0 .. path.len - "/mod.rs".len], ".rs" }));
}

fn exists(fence: ?*Fence, io: std.Io, other: Bytes) !bool {
    _ = Dir.cwd().statFile(io, other, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            Fence.missing(fence, other, if (err == error.NotDir) .NOTDIR else .NOENT);
            return false;
        },
        else => return err,
    };
    return true;
}

pub fn current(init: std.process.Init, manifest: Bytes, started: ?i96) !bool {
    return currentAt(init, manifest, started, "");
}

pub fn currentAt(init: std.process.Init, manifest: Bytes, started: ?i96, cwd: Bytes) !bool {
    return try observe(init, manifest, started, cwd, false) != null;
}

// Only a previously observed Rust source inside this workspace can take
// the edit path. All other entries must match, including absent env vars.
// Return the exact input set that the new compiler must report.
pub fn observe(init: std.process.Init, manifest: Bytes, started: ?i96, cwd: Bytes, allow_edit: bool) !?Bytes {
    return observeGuarded(init, manifest, started, cwd, allow_edit, null);
}

pub fn observeGuarded(init: std.process.Init, manifest: Bytes, started: ?i96, cwd: Bytes, allow_edit: bool, fence: ?*Fence) !?Bytes {
    const arena = init.arena.allocator();
    var edited: ?[]u8 = null;
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    var sources: usize = 0;
    while (lines.next()) |line| {
        if (line.len < 67 or line[65] != ' ') return null;
        const name = line[66..];
        var source: ?Bytes = null;
        const digest = switch (line[0]) {
            'e' => envHash(name, init.environ_map.get(name)),
            's' => blk: {
                const file = if (cwd.len == 0 or Path.isAbsolute(name)) name else try Path.join(init.arena.allocator(), &.{ cwd, name });
                if (try ambiguous(init.arena.allocator(), init.io, file, fence)) return null;
                Fence.watch(fence, file);
                // rustc can reread an include_bytes! input to produce its
                // checksum after expansion. Never publish across such an edit.
                const stamp = Stamp.of(init.io, file) orelse return null;
                if (started) |ns| if (stamp.ctime_ns >= ns) return null;
                source = file;
                sources += 1;
                break :blk try hashFile(init.io, Dir.cwd(), file);
            },
            else => return null,
        };
        const hex = std.fmt.bytesToHex(digest, .lower);
        if (eql(u8, line[1..65], &hex)) continue;
        if (!allow_edit or !ends(u8, name, ".rs")) return null;
        const path = try Dir.cwd().realPathFileAlloc(init.io, source orelse return null, arena);
        if (!starts(u8, path, cwd) or path.len <= cwd.len or path[cwd.len] != '/') return null;
        if (edited == null) edited = try arena.dupe(u8, manifest);
        const offset = @intFromPtr(line.ptr) - @intFromPtr(manifest.ptr) + 1;
        edited.?[offset..][0..64].* = hex;
    }
    if (sources == 0) return null;
    return edited orelse manifest;
}

// The order of checksum lines is not part of rustc's contract.
pub fn sameInputs(arena: std.mem.Allocator, expected: Bytes, actual: Bytes) !bool {
    if (expected.len != actual.len) return false;
    var set: std.StringHashMapUnmanaged(void) = .empty;
    var before = std.mem.tokenizeScalar(u8, expected, '\n');
    while (before.next()) |line| {
        if ((try set.getOrPut(arena, line)).found_existing) return false;
    }
    var after = std.mem.tokenizeScalar(u8, actual, '\n');
    while (after.next()) |line| if (!set.remove(line)) return false;
    return set.count() == 0;
}
