//! Reuses strict debug Cargo units when upstream changes only affected non-generic,
//! non-`#[inline]`, non-`const fn` function bodies and all inputs are provably unchanged.
//!
//! Design goals:
//! - Fail closed: any doubt, mismatch, concurrent edit, or unsupported flag rebuilds.
//! - Zero regression on cold builds and API edits:
//!   - `restore()` runs a lock-free fast pre-check (record presence, flags, env, and only the
//!     40-byte `.rmeta` header `[24..40]` of each `--extern`) before acquiring any upstream lock
//!     or hashing outputs/sources. Cold builds miss in microseconds; API edits miss immediately
//!     without waiting for upstream compilation, preserving T52 metadata pipelining.
//!   - `save()` hashes each output file at most once, verifies `.rmeta` / `.rlib` embedded
//!     `lib.rmeta` crate-hash consistency directly from the archive, trusts upstream's checksummed
//!     `zrust-interface` proof without re-hashing upstream artifacts, and skips archiving
//!     `zrust-reuse/` for leaf crates (0 crate externs) that can never be reuse hits.
//! - Executables (`bin`) are reused only when the cached output is a `zrust-jit-ld` launcher
//!   script, guaranteeing that upstream `.rlib` bodies are loaded fresh from disk at runtime.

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

const read_limit = 16 * 1024 * 1024;
const folder = "zrust-reuse";
const compile_lock_name = "zrust-compile.lock";
const proof_name = "zrust-interface";
const list_version = "zrust-generics-1";
const rmeta_magic = "rust\x00\x00\x00\x0c";
const rmeta_hash_offset = 24;
const rmeta_hash_len = 16;
const rmeta_head_len = rmeta_hash_offset + rmeta_hash_len;
const jit_launcher_prefix = "#!/bin/sh\n# Written by zrust-jit-ld:";

const Header = extern struct {
    flags: Digest,
    environment: Digest,
    quick_externs: Digest,
    dependencies: Digest,
    messages: Digest,
};

const Proof = extern struct {
    rmeta_id: [rmeta_hash_len]u8,
    metadata: Digest,
    generics: Digest,
    archive: Digest,
    dependencies: Digest,
};

fn same(a: Digest, b: Digest) bool {
    return eql(u8, &a, &b);
}

/// Hardware-accelerated SHA-256 on Apple Silicon (~2.4 GB/s) for internal proof/cache integrity.
/// `.d` source verification continues to use BLAKE3 (`sets.hashFile`) to match rustc's checksums.
fn hashFileFast(io: std.Io, dir: Dir, path: []const u8) !Digest {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [256 * 1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buffer}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        hasher.update(buffer[0..n]);
    }
    var out: Digest = undefined;
    hasher.final(&out);
    return out;
}

fn sha256Bytes(bytes: []const u8) Digest {
    var out: Digest = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &out, .{});
    return out;
}

fn report(env: *const Env, name: []const u8, reason: []const u8) void {
    if (env.get("ZRUST_REUSE_VERBOSE") != null) {
        std.debug.print("zrust-reuse {s} {s}\n", .{ name, reason });
    }
}

/// Environment variables that vary per Cargo/harness invocation without changing compiled output.
/// If a crate actually reads any of these via `env!` / `option_env!`, `checkSources` refuses reuse.
fn transient(name: []const u8) bool {
    return eql(u8, name, "CARGO_MAKEFLAGS") or
        eql(u8, name, "LIVE") or
        eql(u8, name, "_") or
        eql(u8, name, "ZRUST_REUSE_VERBOSE");
}

fn readRmetaId(io: std.Io, dir: Dir, path: []const u8) ![rmeta_hash_len]u8 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var head: [rmeta_head_len]u8 = undefined;
    var read_total: usize = 0;
    while (read_total < head.len) {
        const n = file.readStreaming(io, &.{head[read_total..]}) catch |err| switch (err) {
            error.EndOfStream => return error.MetadataMismatch,
            else => return err,
        };
        if (n == 0) return error.MetadataMismatch;
        read_total += n;
    }
    if (!starts(u8, &head, rmeta_magic)) return error.MetadataMismatch;
    return head[rmeta_hash_offset..][0..rmeta_hash_len].*;
}

/// Reads the 16-byte crate hash from the `lib.rmeta` member embedded inside a Unix `ar` `.rlib`.
/// Supports GNU (`lib.rmeta/`) and BSD (`#1/<len>` / `lib.rmeta`) archive headers, and both raw
/// `.rmeta` payloads and Mach-O 64-bit `.rustc`-section wrapped metadata objects (macOS).
pub fn readRlibEmbeddedMetaId(io: std.Io, dir: Dir, path: []const u8) ![rmeta_hash_len]u8 {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var reader_buf: [4096]u8 = undefined;
    var r = file.reader(io, &reader_buf);
    var magic: [8]u8 = undefined;
    r.interface.readSliceAll(&magic) catch return error.ArchiveMismatch;
    if (!eql(u8, &magic, "!<arch>\n")) return error.ArchiveMismatch;

    var offset: u64 = 8;
    var members: usize = 0;
    while (members < 4096) : (members += 1) {
        var hdr: [60]u8 = undefined;
        r.interface.readSliceAll(&hdr) catch return error.ArchiveMismatch;
        if (hdr[58] != '`' or hdr[59] != '\n') return error.ArchiveMismatch;

        const size_str = std.mem.trim(u8, hdr[48..58], " \x00");
        const member_size = std.fmt.parseUnsigned(u64, size_str, 10) catch return error.ArchiveMismatch;
        const payload_start = offset + 60;

        const raw_name = std.mem.trimEnd(u8, hdr[0..16], " ");
        var is_rmeta = false;
        var extra_name_len: u64 = 0;

        if (starts(u8, raw_name, "#1/")) {
            const name_len = std.fmt.parseUnsigned(usize, raw_name[3..], 10) catch return error.ArchiveMismatch;
            if (name_len > member_size or name_len > 256) return error.ArchiveMismatch;
            var name_buf: [256]u8 = undefined;
            r.interface.readSliceAll(name_buf[0..name_len]) catch return error.ArchiveMismatch;
            const actual_name = std.mem.trimEnd(u8, name_buf[0..name_len], "\x00/");
            is_rmeta = eql(u8, actual_name, "lib.rmeta");
            extra_name_len = name_len;
        } else {
            const trimmed = std.mem.trimEnd(u8, raw_name, "/");
            is_rmeta = eql(u8, trimmed, "lib.rmeta");
        }

        if (is_rmeta) {
            const data_start = payload_start + extra_name_len;
            const data_len = member_size - extra_name_len;
            if (data_len < rmeta_head_len) return error.ArchiveMismatch;
            var head: [rmeta_head_len]u8 = undefined;
            r.interface.readSliceAll(&head) catch return error.ArchiveMismatch;
            if (starts(u8, &head, rmeta_magic)) {
                return head[rmeta_hash_offset..][0..rmeta_hash_len].*;
            }
            // Mach-O 64-bit little-endian object wrapping `.rustc` section (`\xcf\xfa\xed\xfe`).
            if (std.mem.readInt(u32, head[0..4], .little) == 0xfeedfacf) {
                const ncmds = std.mem.readInt(u32, head[16..20], .little);
                const sizeofcmds = std.mem.readInt(u32, head[20..24], .little);
                if (32 + @as(u64, sizeofcmds) > data_len or sizeofcmds > 64 * 1024) return error.ArchiveMismatch;
                try r.seekTo(data_start + 32);
                var cmd_pos: u64 = 0;
                var ci: u32 = 0;
                while (ci < ncmds and cmd_pos + 8 <= sizeofcmds) : (ci += 1) {
                    var lc: [8]u8 = undefined;
                    r.interface.readSliceAll(&lc) catch return error.ArchiveMismatch;
                    const cmd = std.mem.readInt(u32, lc[0..4], .little);
                    const cmdsize = std.mem.readInt(u32, lc[4..8], .little);
                    if (cmdsize < 8 or cmd_pos + cmdsize > sizeofcmds) return error.ArchiveMismatch;
                    if (cmd == 0x19 and cmdsize >= 72) { // LC_SEGMENT_64
                        var seg_rest: [64]u8 = undefined;
                        r.interface.readSliceAll(&seg_rest) catch return error.ArchiveMismatch;
                        const nsects = std.mem.readInt(u32, seg_rest[56..60], .little);
                        var si: u32 = 0;
                        while (si < nsects and 72 + (@as(u64, si) + 1) * 80 <= cmdsize) : (si += 1) {
                            var sect: [80]u8 = undefined;
                            r.interface.readSliceAll(&sect) catch return error.ArchiveMismatch;
                            const sectname = std.mem.sliceTo(sect[0..16], 0);
                            if (eql(u8, sectname, ".rmeta") or eql(u8, sectname, ".rustc")) {
                                const sec_size = std.mem.readInt(u64, sect[40..48], .little);
                                const sec_off = std.mem.readInt(u32, sect[48..52], .little);
                                if (sec_size < rmeta_head_len or @as(u64, sec_off) + rmeta_head_len > data_len) {
                                    return error.ArchiveMismatch;
                                }
                                try r.seekTo(data_start + sec_off);
                                var meta_head: [rmeta_head_len]u8 = undefined;
                                r.interface.readSliceAll(&meta_head) catch return error.ArchiveMismatch;
                                if (!starts(u8, &meta_head, rmeta_magic)) return error.ArchiveMismatch;
                                return meta_head[rmeta_hash_offset..][0..rmeta_hash_len].*;
                            }
                        }
                    }
                    cmd_pos += cmdsize;
                    try r.seekTo(data_start + 32 + cmd_pos);
                }
            }
            return error.ArchiveMismatch;
        }

        const next_offset = payload_start + member_size + (member_size & 1);
        r.seekTo(next_offset) catch return error.ArchiveMismatch;
        offset = next_offset;
    }
    return error.ArchiveMismatch;
}

fn verifyJitLauncher(io: std.Io, dir: Dir, path: []const u8) !void {
    const file = try dir.openFile(io, path, .{});
    defer file.close(io);
    var buf: [jit_launcher_prefix.len]u8 = undefined;
    var total: usize = 0;
    while (total < buf.len) {
        const n = file.readStreaming(io, &.{buf[total..]}) catch |err| switch (err) {
            error.EndOfStream => return error.NotJitLauncher,
            else => return err,
        };
        if (n == 0) return error.NotJitLauncher;
        total += n;
    }
    if (!eql(u8, &buf, jit_launcher_prefix)) return error.NotJitLauncher;
}

const Unit = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    env: *const Env,
    args: []const []const u8,
    name: []const u8,
    parent: Dir,
    binary: bool,
    has_crate_externs: bool,
    stem: []const u8,
    flags: Digest,
    environment: Digest,

    fn init(init_data: std.process.Init, args: []const []const u8, env: *const Env, name: []const u8) !Unit {
        const arena = init_data.arena.allocator();
        const io = init_data.io;
        if (!eql(u8, env.get("ZRUST_REUSE") orelse "", "1")) return error.Disabled;
        if (eql(u8, env.get("ZRUST_REUSE_TOOLS") orelse "", "")) return error.UnknownToolchain;
        if (!incremental.isNamePart(name) or env.get("ZRUST_GENERICS_IN_METADATA") != null) return error.Unsupported;

        var dir: ?[]const u8 = null;
        var kind: ?[]const u8 = null;
        var emit: ?[]const u8 = null;
        var suffix: []const u8 = "";
        var has_crate_externs = false;

        var flags = cache.Hasher.init();
        flags.flag("zrust-reuse-2");
        flags.flag(try Dir.cwd().realPathFileAlloc(io, ".", arena));

        for (args, 0..) |arg, i| {
            flags.flag(arg);
            if (cli.isResponseFile(arg) or starts(u8, arg, "--sysroot") or starts(u8, arg, "--extern=") or
                starts(u8, arg, "-l") or eql(u8, arg, "--test") or eql(u8, arg, "-o") or
                starts(u8, arg, "native=") or starts(u8, arg, "-Lnative")) return error.Unsupported;
            if (eql(u8, arg, "--extern") and i + 1 < args.len) {
                const value = args[i + 1];
                if (std.mem.indexOfScalar(u8, value, '=')) |eq| {
                    const ext_path = value[eq + 1 ..];
                    if (ends(u8, ext_path, ".rmeta") or ends(u8, ext_path, ".rlib")) {
                        has_crate_externs = true;
                    }
                }
            }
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
        if (!ends(u8, out, "/out") or std.mem.indexOf(u8, out, "/" ++ cargo.target ++ "/debug/build/") == null) {
            return error.Unsupported;
        }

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
            .has_crate_externs = has_crate_externs,
            .flags = flags.final(),
            .environment = environment.final(),
            .stem = try std.mem.concat(arena, u8, &.{ name, suffix }),
            .parent = try Dir.cwd().openDir(io, std.fs.path.dirname(out).?, .{}),
        };
    }

    fn read(u: Unit, dir: Dir, path: []const u8) ![]const u8 {
        return dir.readFileAlloc(u.io, path, u.arena, .limited(read_limit));
    }

    /// Lock-free quick fingerprint of all `--extern` dependencies:
    /// - `.rmeta`/`.rlib`: reads ONLY the 40-byte `.rmeta` header (`[24..40]`).
    /// - `.dylib` (proc macros): reads `stat` `(size, mtime)`.
    /// Used to reject API/generic/inline/const/macro misses in microseconds without blocking on
    /// upstream compilation locks.
    fn quickExterns(u: Unit) !Digest {
        var key = cache.Hasher.init();
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            if (i + 1 >= u.args.len) return error.UnknownExtern;
            const value = u.args[i + 1];
            const path = value[(std.mem.indexOfScalar(u8, value, '=') orelse return error.UnknownExtern) + 1 ..];
            if (ends(u8, path, ".dylib")) {
                const st = try Dir.cwd().statFile(u.io, path, .{});
                var stamp: [16]u8 = undefined;
                std.mem.writeInt(u64, stamp[0..8], st.size, .little);
                std.mem.writeInt(i64, stamp[8..16], @truncate(st.mtime.nanoseconds), .little);
                key.flag(path);
                key.flag(&stamp);
                continue;
            }
            if (!ends(u8, path, ".rmeta") and !ends(u8, path, ".rlib")) return error.UnknownExtern;
            const out = std.fs.path.dirname(path) orelse return error.UnknownExtern;
            if (!ends(u8, out, "/out")) return error.UnknownExtern;
            const base = std.fs.path.stem(path);
            const rmeta_path = try std.fmt.allocPrint(u.arena, "{s}/{s}.rmeta", .{ out, base });
            const id = try readRmetaId(u.io, .cwd(), rmeta_path);
            key.flag(path);
            key.flag(&id);
        }
        return key.final();
    }

    const DepResult = struct {
        quick: Digest,
        full: Digest,
    };

    const ExternCheck = struct {
        path: []const u8,
        is_dylib: bool,
        quick_stamp: [16]u8 = undefined,
        proof: Proof = undefined,
        dylib_hash: Digest = undefined,
        err: ?anyerror = null,
    };

    fn verifyOneExtern(io: std.Io, item: *ExternCheck, verify_files: bool) void {
        verifyOneExternImpl(io, item, verify_files) catch |err| {
            item.err = err;
        };
    }

    fn verifyOneExternImpl(io: std.Io, item: *ExternCheck, verify_files: bool) !void {
        const path = item.path;
        if (item.is_dylib) {
            const st = try Dir.cwd().statFile(io, path, .{});
            std.mem.writeInt(u64, item.quick_stamp[0..8], st.size, .little);
            std.mem.writeInt(i64, item.quick_stamp[8..16], @truncate(st.mtime.nanoseconds), .little);
            item.dylib_hash = try hashFileFast(io, .cwd(), path);
            return;
        }
        const out = std.fs.path.dirname(path) orelse return error.UnknownExtern;
        if (!ends(u8, out, "/out")) return error.UnknownExtern;
        var parent = try Dir.cwd().openDir(io, std.fs.path.dirname(out).?, .{});
        defer parent.close(io);

        const lock = parent.openFile(io, compile_lock_name, .{ .lock = .shared }) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        defer if (lock) |f| f.close(io);

        var proof_buf: [@sizeOf(Proof) + 32]u8 = undefined;
        const pf = try parent.openFile(io, "out/" ++ proof_name, .{});
        defer pf.close(io);
        var got: usize = 0;
        while (got < proof_buf.len) {
            const n = pf.readStreaming(io, &.{proof_buf[got..]}) catch |err| switch (err) {
                error.EndOfStream => return error.BadProof,
                else => return err,
            };
            if (n == 0) return error.BadProof;
            got += n;
        }
        // Ensure no trailing bytes.
        var extra: [1]u8 = undefined;
        if ((pf.readStreaming(io, &.{&extra}) catch 0) != 0) return error.BadProof;
        if (!same(cache.contentsHash(proof_buf[32..]), proof_buf[0..32].*)) return error.BadProof;
        const proof = std.mem.bytesToValue(Proof, proof_buf[32..]);

        if (verify_files) {
            const base = std.fs.path.stem(path);
            var path_buf: [1024]u8 = undefined;
            const meta_path = std.fmt.bufPrint(&path_buf, "out/{s}.rmeta", .{base}) catch return error.MetadataMismatch;
            const rmeta_id = try readRmetaId(io, parent, meta_path);
            if (!eql(u8, &rmeta_id, &proof.rmeta_id) or !same(try hashFileFast(io, parent, meta_path), proof.metadata)) {
                return error.MetadataMismatch;
            }
            const list_path = std.fmt.bufPrint(&path_buf, "out/{s}.zrgenerics", .{base}) catch return error.GenericListMismatch;
            const lf = try parent.openFile(io, list_path, .{});
            defer lf.close(io);
            var lh = std.crypto.hash.sha2.Sha256.init(.{});
            var lbuf: [64 * 1024]u8 = undefined;
            var tail: [list_version.len]u8 = undefined;
            var total_len: usize = 0;
            while (true) {
                const n = lf.readStreaming(io, &.{&lbuf}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n == 0) break;
                lh.update(lbuf[0..n]);
                if (n >= list_version.len) {
                    @memcpy(&tail, lbuf[n - list_version.len .. n]);
                } else {
                    const keep = @min(total_len, list_version.len - n);
                    if (keep > 0) std.mem.copyForwards(u8, tail[0..keep], tail[list_version.len - keep .. list_version.len]);
                    @memcpy(tail[keep .. keep + n], lbuf[0..n]);
                    if (keep + n < list_version.len) {
                        std.mem.copyBackwards(u8, tail[list_version.len - (keep + n) .. list_version.len], tail[0 .. keep + n]);
                    }
                }
                total_len += n;
            }
            var list_digest: Digest = undefined;
            lh.final(&list_digest);
            if (total_len < list_version.len or !eql(u8, &tail, list_version) or !same(list_digest, proof.generics)) {
                return error.GenericListMismatch;
            }
            if (ends(u8, path, ".rlib")) {
                if (!same(try hashFileFast(io, .cwd(), path), proof.archive)) return error.ArchiveMismatch;
            }
        }
        item.proof = proof;
    }

    /// Reads upstream `zrust-interface` proofs under each upstream unit's shared `compile_lock_name`.
    /// When `verify_files` is true (used in `restore()`), re-hashes every upstream `.rmeta`,
    /// `.zrgenerics`, `.rlib`, and `.dylib` directly from disk in parallel across cores.
    /// When `verify_files` is false (used in `save()` right after `rustc` finished), trusts each
    /// upstream unit's BLAKE3-authenticated `zrust-interface` proof without re-hashing upstream
    /// megabytes.
    fn dependencies(u: Unit, verify_files: bool) !DepResult {
        var items: std.ArrayList(ExternCheck) = .empty;
        for (u.args, 0..) |arg, i| {
            if (!eql(u8, arg, "--extern")) continue;
            if (i + 1 >= u.args.len) return error.UnknownExtern;
            const value = u.args[i + 1];
            const path = value[(std.mem.indexOfScalar(u8, value, '=') orelse return error.UnknownExtern) + 1 ..];
            if (ends(u8, path, ".dylib")) {
                try items.append(u.arena, .{ .path = path, .is_dylib = true });
            } else if (ends(u8, path, ".rmeta") or ends(u8, path, ".rlib")) {
                try items.append(u.arena, .{ .path = path, .is_dylib = false });
            } else {
                return error.UnknownExtern;
            }
        }

        if (verify_files and items.items.len > 1) {
            var group: std.Io.Group = .init;
            var next: std.atomic.Value(usize) = .init(0);
            const workers = @min(items.items.len, @min(8, std.Thread.getCpuCount() catch 4));
            const Worker = struct {
                fn run(io: std.Io, slice: []ExternCheck, idx: *std.atomic.Value(usize)) void {
                    while (true) {
                        const k = idx.fetchAdd(1, .monotonic);
                        if (k >= slice.len) return;
                        verifyOneExtern(io, &slice[k], true);
                    }
                }
            };
            for (1..workers) |_| group.async(u.io, Worker.run, .{ u.io, items.items, &next });
            Worker.run(u.io, items.items, &next);
            try group.await(u.io);
        } else {
            for (items.items) |*item| verifyOneExtern(u.io, item, verify_files);
        }

        var quick = cache.Hasher.init();
        var full = cache.Hasher.init();
        for (items.items) |item| {
            if (item.err) |e| return e;
            if (item.is_dylib) {
                quick.flag(item.path);
                quick.flag(&item.quick_stamp);
                full.external(item.path, item.dylib_hash);
            } else {
                quick.flag(item.path);
                quick.flag(&item.proof.rmeta_id);
                full.flag(&item.proof.rmeta_id);
                full.external(item.path, item.proof.generics);
                full.external(item.path, item.proof.dependencies);
            }
        }
        return .{ .quick = quick.final(), .full = full.final() };
    }

    /// Checks every source file listed in rustc's `.d` dep-info against its recorded BLAKE3
    /// checksum, and rejects any crate that queried a transient env var via `# env-dep:`.
    fn checkSources(u: Unit, data: []const u8) !void {
        var lines = std.mem.splitScalar(u8, data, '\n');
        const rule = lines.next() orelse return error.NoSources;
        const at = std.mem.indexOf(u8, rule, ": ") orelse return error.NoSources;
        var files = std.mem.tokenizeScalar(u8, rule[at + 2 ..], ' ');
        var missing: std.StringHashMapUnmanaged(void) = .empty;
        while (files.next()) |file| try missing.put(u.arena, file, {});
        if (missing.count() == 0) return error.NoSources;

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
        const deps = try u.dependencies(false);
        var out = try u.parent.openDir(u.io, "out", .{ .iterate = true });
        defer out.close(u.io);

        if (!u.binary) {
            const base = try std.fmt.allocPrint(u.arena, "lib{s}", .{u.stem});
            const rmeta_name = try std.mem.concat(u.arena, u8, &.{ base, ".rmeta" });
            const rlib_name = try std.mem.concat(u.arena, u8, &.{ base, ".rlib" });
            const list_name = try std.mem.concat(u.arena, u8, &.{ base, ".zrgenerics" });

            // Prove `.rmeta` and `.rlib`'s embedded `lib.rmeta` agree on the exact 16-byte crate hash.
            const rmeta_id = try readRmetaId(u.io, out, rmeta_name);
            const rlib_meta_id = try readRlibEmbeddedMetaId(u.io, out, rlib_name);
            if (!eql(u8, &rmeta_id, &rlib_meta_id)) return error.MetaRlibMismatch;

            const list = try u.read(out, list_name);
            if (!ends(u8, list, list_version)) return error.GenericListMismatch;

            // Leaf crates (0 crate externs) can never be reuse hits: only publish their proof.
            if (!u.has_crate_externs) {
                const proof = Proof{
                    .rmeta_id = rmeta_id,
                    .metadata = try hashFileFast(u.io, out, rmeta_name),
                    .generics = sha256Bytes(list),
                    .archive = try hashFileFast(u.io, out, rlib_name),
                    .dependencies = deps.full,
                };
                const bytes = std.mem.toBytes(proof);
                try out.writeFile(u.io, .{ .sub_path = proof_name, .data = &(cache.contentsHash(&bytes) ++ bytes) });
                return;
            }

            // Dependent library: single-pass hash + hardLink all outputs into `zrust-reuse/`,
            // then derive `Proof` from the already-computed hashes (no double hashing!).
            const dep = try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem});
            try u.checkSources(try u.read(out, dep));

            try u.parent.deleteTree(u.io, folder);
            var store = try u.parent.createDirPathOpen(u.io, folder, .{});
            defer store.close(u.io);

            var rmeta_hash: ?Digest = null;
            var rlib_hash: ?Digest = null;
            const list_hash = sha256Bytes(list);

            var entries: std.ArrayList(sets.Entry) = .empty;
            var walker = try out.walk(u.arena);
            defer walker.deinit();
            while (try walker.next(u.io)) |item| {
                if (item.kind == .directory) continue;
                if (item.kind != .file or std.mem.indexOfScalar(u8, item.path, '\n') != null) return error.UnknownOutput;
                if (eql(u8, item.path, proof_name)) continue;
                if (ends(u8, item.path, ".rcgu.o") and std.fs.path.dirname(item.path) == null) continue;

                const path = try u.arena.dupe(u8, item.path);
                const blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(path)});
                try out.hardLink(path, store, blob, u.io, .{});
                const h = if (eql(u8, path, list_name)) list_hash else try hashFileFast(u.io, store, blob);
                if (eql(u8, path, rmeta_name)) rmeta_hash = h;
                if (eql(u8, path, rlib_name)) rlib_hash = h;
                const st = try out.statFile(u.io, path, .{});
                try entries.append(u.arena, .{ .path = path, .placing = .link, .size = st.size, .hash = h });
            }
            const proof = Proof{
                .rmeta_id = rmeta_id,
                .metadata = rmeta_hash orelse return error.MetadataMismatch,
                .generics = list_hash,
                .archive = rlib_hash orelse return error.ArchiveMismatch,
                .dependencies = deps.full,
            };
            const proof_bytes = std.mem.toBytes(proof);
            const proof_data = cache.contentsHash(&proof_bytes) ++ proof_bytes;
            try out.writeFile(u.io, .{ .sub_path = proof_name, .data = &proof_data });
            const proof_blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(proof_name)});
            try out.hardLink(proof_name, store, proof_blob, u.io, .{});
            try entries.append(u.arena, .{
                .path = proof_name,
                .placing = .link,
                .size = proof_data.len,
                .hash = sha256Bytes(&proof_data),
            });

            try store.writeFile(u.io, .{ .sub_path = "stderr", .data = messages });
            const header = Header{
                .flags = u.flags,
                .environment = u.environment,
                .quick_externs = deps.quick,
                .dependencies = deps.full,
                .messages = cache.contentsHash(messages),
            };
            const body = try std.mem.concat(u.arena, u8, &.{
                std.mem.asBytes(&header),
                try sets.printManifest(u.arena, entries.items),
            });
            try store.writeFile(u.io, .{
                .sub_path = "record",
                .data = try std.mem.concat(u.arena, u8, &.{ &cache.contentsHash(body), body }),
            });
            return;
        }

        // Binary (`bin`): only cache if it has crate externs AND is a `zrust-jit-ld` launcher.
        if (!u.has_crate_externs) return;
        try verifyJitLauncher(u.io, out, u.stem);
        const dep = try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem});
        try u.checkSources(try u.read(out, dep));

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
            const blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(path)});
            try out.hardLink(path, store, blob, u.io, .{});
            const st = try out.statFile(u.io, path, .{});
            try entries.append(u.arena, .{
                .path = path,
                .placing = .link,
                .size = st.size,
                .hash = try hashFileFast(u.io, store, blob),
            });
        }

        try store.writeFile(u.io, .{ .sub_path = "stderr", .data = messages });
        const header = Header{
            .flags = u.flags,
            .environment = u.environment,
            .quick_externs = deps.quick,
            .dependencies = deps.full,
            .messages = cache.contentsHash(messages),
        };
        const body = try std.mem.concat(u.arena, u8, &.{
            std.mem.asBytes(&header),
            try sets.printManifest(u.arena, entries.items),
        });
        try store.writeFile(u.io, .{
            .sub_path = "record",
            .data = try std.mem.concat(u.arena, u8, &.{ &cache.contentsHash(body), body }),
        });
    }

    fn restore(u: Unit) ![]const u8 {
        if (!u.has_crate_externs) return error.LeafCrate;
        // Step 1: Lock-free fast pre-check. Rejects cold builds and API/generic/inline/const/macro
        // edits in microseconds without acquiring any upstream lock or staging any file.
        var store = u.parent.openDir(u.io, folder, .{}) catch return error.NoRecord;
        defer store.close(u.io);

        const record = try u.read(store, "record");
        if (record.len < 32 + @sizeOf(Header) or !same(record[0..32].*, cache.contentsHash(record[32..]))) {
            return error.BadRecord;
        }
        const header = std.mem.bytesToValue(Header, record[32..][0..@sizeOf(Header)]);
        if (!same(header.flags, u.flags)) return error.FlagsChanged;
        if (!same(header.environment, u.environment)) return error.EnvironmentChanged;

        const quick = try u.quickExterns();
        if (!same(header.quick_externs, quick)) return error.ExternInterfaceChanged;

        // Step 2: Upstream interface hashes match — now perform full cryptographic verification.
        const entries = try sets.parseManifest(u.arena, record[32 + @sizeOf(Header) ..]) orelse return error.BadRecord;
        const messages = try u.read(store, "stderr");
        if (!same(header.messages, cache.contentsHash(messages))) return error.BadMessages;

        const dep_path = try std.fmt.allocPrint(u.arena, "{s}.d", .{u.stem});
        const dep_blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(dep_path)});
        try u.checkSources(try u.read(store, dep_blob));

        if (u.binary) {
            const bin_blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(u.stem)});
            try verifyJitLauncher(u.io, store, bin_blob);
        }

        const deps = try u.dependencies(true);
        if (!same(header.dependencies, deps.full)) return error.DependencyChanged;

        // Step 3: Stage and verify every cached output before atomically publishing `out/`.
        const stage = "zrust-stage";
        try u.parent.deleteTree(u.io, stage);
        var dest = try u.parent.createDirPathOpen(u.io, stage, .{});
        defer dest.close(u.io);
        errdefer u.parent.deleteTree(u.io, stage) catch {};

        for (entries) |entry| {
            if (std.fs.path.dirname(entry.path)) |dir| try dest.createDirPath(u.io, dir);
            const blob = try std.fmt.allocPrint(u.arena, "{x}.zr", .{cache.contentsHash(entry.path)});
            try store.hardLink(blob, dest, entry.path, u.io, .{});
            if (!same(entry.hash, try hashFileFast(u.io, dest, entry.path))) return error.DamagedOutput;
        }

        if (!u.binary) {
            const base = try std.fmt.allocPrint(u.arena, "lib{s}", .{u.stem});
            const rmeta_id = try readRmetaId(u.io, dest, try std.mem.concat(u.arena, u8, &.{ base, ".rmeta" }));
            const rlib_meta_id = try readRlibEmbeddedMetaId(u.io, dest, try std.mem.concat(u.arena, u8, &.{ base, ".rlib" }));
            if (!eql(u8, &rmeta_id, &rlib_meta_id)) return error.MetaRlibMismatch;
        }

        // Remove empty `out/` if Cargo pre-created it so `rename(stage, "out")` succeeds atomically.
        u.parent.deleteTree(u.io, "out") catch {};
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

    // Fast path: attempt restore BEFORE acquiring our own compile lock so cold/API misses stay
    // lock-free during the pre-check, then acquire compile_lock exclusively for rustc + save().
    if (u.restore()) |messages| {
        report(env, u.name, "hit");
        var lines = std.mem.tokenizeScalar(u8, messages, '\n');
        while (lines.next()) |line| {
            if (starts(u8, line, "zrust-backend-audit-v1:")) continue;
            try File.stderr().writeStreamingAll(u.io, line);
            try File.stderr().writeStreamingAll(u.io, "\n");
        }
        return 0;
    } else |err| report(env, u.name, @errorName(err));

    const lock = u.parent.createFile(u.io, compile_lock_name, .{ .truncate = false, .lock = .exclusive }) catch |err| {
        report(env, u.name, @errorName(err));
        return null;
    };
    defer lock.close(u.io);

    // Clear any stale proof before spawning rustc so a failed compilation can never vouch for itself.
    u.parent.deleteFile(u.io, "out/" ++ proof_name) catch {};

    // Forward stderr immediately so Cargo receives metadata artifact notifications in real time (T52).
    const need_messages = u.has_crate_externs;
    var child = std.process.spawn(u.io, .{
        .argv = argv,
        .environ_map = env,
        .stderr = if (need_messages) .pipe else .inherit,
    }) catch |err| {
        report(env, u.name, @errorName(err));
        return null;
    };
    defer child.kill(u.io);

    var messages: std.ArrayList(u8) = .empty;
    if (need_messages) {
        var buffer: [16384]u8 = undefined;
        while (true) {
            const n = child.stderr.?.readStreaming(u.io, &.{&buffer}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            try File.stderr().writeStreamingAll(u.io, buffer[0..n]);
            if (messages.items.len <= read_limit) try messages.appendSlice(u.arena, buffer[0..n]);
        }
    }

    const term = try child.wait(u.io);
    if (term != .exited) return 1;
    if (term.exited == 0 and (!need_messages or messages.items.len <= read_limit)) {
        u.save(messages.items) catch |err| report(env, u.name, @errorName(err));
    }
    return term.exited;
}

test "extracts embedded lib.rmeta crate hash from GNU and BSD ar archives" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var rmeta: [rmeta_head_len]u8 = undefined;
    @memcpy(rmeta[0..8], rmeta_magic);
    @memset(rmeta[8..24], 0x11);
    const expected = [rmeta_hash_len]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    @memcpy(rmeta[24..40], &expected);

    // GNU ar format (`lib.rmeta/`) preceded by an odd-sized dummy member to test padding.
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, "!<arch>\n");
        try buf.appendSlice(std.testing.allocator, "dummy.o/        0           0     0     100644  3         `\n");
        try buf.appendSlice(std.testing.allocator, "abc\n"); // 3 bytes + 1 padding newline
        try buf.appendSlice(std.testing.allocator, "lib.rmeta/      0           0     0     100644  40        `\n");
        try buf.appendSlice(std.testing.allocator, &rmeta);
        try tmp.dir.writeFile(io, .{ .sub_path = "gnu.rlib", .data = buf.items });
        const got = try readRlibEmbeddedMetaId(io, tmp.dir, "gnu.rlib");
        try std.testing.expectEqualSlices(u8, &expected, &got);
    }

    // BSD ar format (`#1/12` with NUL-padded `lib.rmeta\0\0\0`).
    {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, "!<arch>\n");
        try buf.appendSlice(std.testing.allocator, "#1/12           0           0     0     100644  52        `\n");
        try buf.appendSlice(std.testing.allocator, "lib.rmeta\x00\x00\x00");
        try buf.appendSlice(std.testing.allocator, &rmeta);
        try tmp.dir.writeFile(io, .{ .sub_path = "bsd.rlib", .data = buf.items });
        const got = try readRlibEmbeddedMetaId(io, tmp.dir, "bsd.rlib");
        try std.testing.expectEqualSlices(u8, &expected, &got);
    }

    // Mach-O 64-bit wrapped `.rustc` section inside BSD ar (`lib.rmeta`).
    {
        var macho: [32 + 72 + 80 + rmeta_head_len]u8 = @splat(0);
        std.mem.writeInt(u32, macho[0..4], 0xfeedfacf, .little);
        std.mem.writeInt(u32, macho[16..20], 1, .little); // ncmds
        std.mem.writeInt(u32, macho[20..24], 72 + 80, .little); // sizeofcmds
        std.mem.writeInt(u32, macho[32..36], 0x19, .little); // LC_SEGMENT_64
        std.mem.writeInt(u32, macho[36..40], 72 + 80, .little); // cmdsize
        std.mem.writeInt(u32, macho[32 + 64 ..][0..4], 1, .little); // nsects
        @memcpy(macho[32 + 72 ..][0..6], ".rustc");
        std.mem.writeInt(u64, macho[32 + 72 + 40 ..][0..8], rmeta_head_len, .little); // size
        std.mem.writeInt(u32, macho[32 + 72 + 48 ..][0..4], 32 + 72 + 80, .little); // offset
        @memcpy(macho[32 + 72 + 80 ..], &rmeta);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(std.testing.allocator);
        try buf.appendSlice(std.testing.allocator, "!<arch>\n");
        var size_field: [10]u8 = @splat(' ');
        _ = std.fmt.bufPrint(&size_field, "{d}", .{12 + macho.len}) catch unreachable;
        try buf.appendSlice(std.testing.allocator, "#1/12           0           0     0     100644  ");
        try buf.appendSlice(std.testing.allocator, &size_field);
        try buf.appendSlice(std.testing.allocator, "`\nlib.rmeta\x00\x00\x00");
        try buf.appendSlice(std.testing.allocator, &macho);
        try tmp.dir.writeFile(io, .{ .sub_path = "macho.rlib", .data = buf.items });
        const got = try readRlibEmbeddedMetaId(io, tmp.dir, "macho.rlib");
        try std.testing.expectEqualSlices(u8, &expected, &got);
    }

    // Corrupt magic must fail closed.
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.rlib", .data = "not an archive" });
    try std.testing.expectError(error.ArchiveMismatch, readRlibEmbeddedMetaId(io, tmp.dir, "bad.rlib"));
}

test "verifies zrust-jit-ld launcher header" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{ .sub_path = "launcher", .data = jit_launcher_prefix ++ " rest\n" });
    try verifyJitLauncher(io, tmp.dir, "launcher");

    try tmp.dir.writeFile(io, .{ .sub_path = "macho", .data = "\xcf\xfa\xed\xfe binary bytes" });
    try std.testing.expectError(error.NotJitLauncher, verifyJitLauncher(io, tmp.dir, "macho"));
}
