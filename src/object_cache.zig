//! A cache of the object files ZRust writes, keyed by what they are made from: the bytes of a ZRMIR module and
//! everything outside of it that decides the object (the executable, backend and output capability, plus the LLVM
//! half and its version for LLVM-capable modes). A module that comes again, in another compilation, another target directory or another
//! checkout, is copied out of the cache instead of being compiled. `docs/ZRMIR.md` §8 describes it.
//!
//! The cache is off unless `ZRUST_OBJECT_CACHE` names its directory. Any number of `zrust-codegen` processes may use
//! one directory at a time: an entry is a clone of the object where the file system makes those (`cloneFile`), and
//! otherwise written under a temporary name and renamed into place, so a reader sees a whole object file or none. A
//! failure of the cache is never a failure of the build: an entry that cannot be read is a miss, and one that cannot be
//! written is left out.

const builtin = @import("builtin");
const std = @import("std");

/// The directory of the cache. Unset or empty leaves the cache off.
pub const dir_env = "ZRUST_OBJECT_CACHE";
/// The most the cache may hold, in MiB, before its least recently used entries are removed.
pub const max_env = "ZRUST_OBJECT_CACHE_MAX_MB";

const bytes_per_mib = 1024 * 1024;
/// What `ZRUST_OBJECT_CACHE_MAX_MB` defaults to: 10 GiB, a few clean builds of a large workspace in debug.
pub const default_max_mib = 10 * 1024;
/// Once past its limit, the cache is trimmed to this share of it, so that the next few compilations do not have to
/// trim it again.
const trim_to_percent = 80;
/// A process that stored anything trims the cache, unless one did within this long. Trimming walks the whole cache, a
/// `stat` for each entry (over a tenth of a second for the 35,000 objects of a default cache three quarters full), and a
/// build is hundreds of processes that end within seconds of each other.
const trim_interval_s = 60;
/// Its time of modification is when the cache was last walked. Not an entry: it lacks their extension.
const trim_stamp = "last-trim";
/// Changes whenever the way keys are made or entries are laid out changes, so that an old cache is simply missed.
const layout_version = "zrust-object-cache-1";
/// How far into a module the `opt_level` field is looked for (`peekOptLevel`). It follows the target, which is a few
/// hundred bytes long; a module where it is further away is treated as one whose level is unknown.
const peek_window = 4096;
/// Entries are spread over directories named by the first hex digits of their key, so that none grows too large.
const fanout_digits = 2;
const entry_extension = ".o";

const Hash = std.crypto.hash.Blake3;
pub const Digest = [Hash.digest_length]u8;
/// The name of an entry: its key in lowercase hex.
pub const Key = [Hash.digest_length * 2]u8;

/// What every key of one `zrust-codegen` process has in common: anything besides the module that decides the object.
/// `program` and `library` are the bytes of `zrust-codegen` and of the library with its LLVM half.
pub fn salt(
    program: []const u8,
    library: []const u8,
    llvm_version: []const u8,
    backend: []const u8,
    output: []const u8,
) Digest {
    return hashParts(&.{ layout_version, program, library, llvm_version, backend, output });
}

/// Explicit strict zjit objects are always written by the native executable, never by LLVM. Its helpers are
/// generated separately; their symbol ABI is part of this executable. Keep this namespace disjoint from every
/// mixed/LLVM cache, including older strict keys, and distinguish obj+helpers from standalone objects.
pub fn nativeSalt(program: []const u8, output: []const u8) Digest {
    return hashParts(&.{ "zrust-object-cache-native-1", program, "zjit", output });
}

/// Auto can look up a natively compiled unit before loading LLVM. A refusal must
/// never populate this namespace or the strict native one.
pub fn autoNativeSalt(program: []const u8, output: []const u8) Digest {
    return hashParts(&.{ "zrust-object-cache-auto-native-1", program, output });
}

/// The key of the mark `Cache.mark` leaves for a module auto sent to LLVM after zjit refused or left it, under the
/// auto native salt. Disjoint from every object key, so a mark is never copied out as an object.
pub fn llvmMarkKey(auto_native_salt: *const Digest, module: []const u8) Key {
    const mark_salt = hashParts(&.{ "zrust-object-cache-auto-llvm-mark-1", auto_native_salt });
    return key(&mark_salt, module);
}

/// What `stat` says about a file's bytes. A program that rewrites a file changes its ctime, which no one but the
/// kernel sets, and a file put in its place has another inode; so two equal stamps of one path name the same bytes.
pub const Stamp = struct {
    inode: u64,
    size: u64,
    mtime_ns: i96,
    ctime_ns: i96,

    /// The stamp of `path`, or null when it cannot be had: absent, unreadable, or a file system without inodes.
    pub fn of(io: std.Io, path: []const u8) ?Stamp {
        const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
        if (stat.kind != .file or stat.inode == 0) return null;
        return .{
            .inode = @intCast(stat.inode),
            .size = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
            .ctime_ns = stat.ctime.nanoseconds,
        };
    }

    /// Whether the file was last changed long enough ago that a change in the same tick of a coarse clock as `now`
    /// cannot go unseen by the next stat (the "racily clean" files of git).
    pub fn settled(stamp: Stamp, now_ns: i96) bool {
        const margin_ns = 2 * std.time.ns_per_s;
        return @max(stamp.mtime_ns, stamp.ctime_ns) < now_ns - margin_ns;
    }
};

/// The question a memo answers: a salt and everything it was computed from, as file paths with their stamps. Memos
/// spare a process the reads behind a salt (`Cache.recall`): hashing the executable, and on macOS loading LLVM for its
/// version. The answer is the very digest a process without the memo computes, so keys are unchanged.
pub const Question = struct {
    hash: Hash,

    pub fn init(kind: []const u8) Question {
        var question: Question = .{ .hash = Hash.init(.{}) };
        question.part("zrust-object-cache-memo-1");
        question.part(kind);
        return question;
    }

    pub fn part(question: *Question, bytes: []const u8) void {
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, bytes.len, .little);
        question.hash.update(&length);
        question.hash.update(bytes);
    }

    /// A file the answer depends on: its path and its stamp, or that there is none (`null`), which is as much a
    /// part of the answer when a search would have found a file there first.
    pub fn file(question: *Question, path: []const u8, stamp: ?Stamp) void {
        question.part(path);
        var bytes: [1 + 8 + 8 + 12 + 12]u8 = @splat(0);
        if (stamp) |s| {
            bytes[0] = 1;
            std.mem.writeInt(u64, bytes[1..9], s.inode, .little);
            std.mem.writeInt(u64, bytes[9..17], s.size, .little);
            std.mem.writeInt(i96, bytes[17..29], s.mtime_ns, .little);
            std.mem.writeInt(i96, bytes[29..41], s.ctime_ns, .little);
        }
        question.part(&bytes);
    }

    pub fn final(question: *Question) Key {
        var digest: Digest = undefined;
        question.hash.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};

const memo_len = 2 * Hash.digest_length;

/// The bytes of a memo: the answer, then a check over the question and the answer, so that a memo cut short by a
/// writer that died, or written by two processes at once, is no answer at all.
fn memoBytes(question: *const Key, answer: *const Digest) [memo_len]u8 {
    var bytes: [memo_len]u8 = undefined;
    bytes[0..Hash.digest_length].* = answer.*;
    bytes[Hash.digest_length..].* = hashParts(&.{ "zrust-object-cache-memo-check-1", question, answer });
    return bytes;
}

fn hashParts(parts: []const []const u8) Digest {
    var hash = Hash.init(.{});
    for (parts) |part| {
        // Each part is preceded by its length, so that no two different lists of parts hash the same bytes.
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, part.len, .little);
        hash.update(&length);
        hash.update(part);
    }
    var digest: Digest = undefined;
    hash.final(&digest);
    return digest;
}

/// The key of the object file compiled from `module` by the process `salt` describes.
pub fn key(process_salt: *const Digest, module: []const u8) Key {
    var hash = Hash.init(.{});
    hash.update(process_salt);
    hash.update(module);
    var digest: Digest = undefined;
    hash.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// The value of the module's `opt_level` field, read from the text without decoding it. Null when it is not within
/// the first `peek_window` bytes, as in a module that is not in canonical form.
pub fn peekOptLevel(module: []const u8) ?[]const u8 {
    const field = "\"opt_level\":\"";
    const window = module[0..@min(module.len, peek_window)];
    const start = (std.mem.indexOf(u8, window, field) orelse return null) + field.len;
    const length = std.mem.indexOfScalar(u8, window[start..], '"') orelse return null;
    return window[start..][0..length];
}

/// How large the cache may grow: `ZRUST_OBJECT_CACHE_MAX_MB`, a positive number of MiB, or the default.
pub fn maxBytes(value: ?[]const u8) error{InvalidValue}!u64 {
    const text = value orelse return default_max_mib * bytes_per_mib;
    if (text.len == 0) return default_max_mib * bytes_per_mib;
    const mib = std.fmt.parseInt(u64, text, 10) catch return error.InvalidValue;
    if (mib == 0) return error.InvalidValue;
    return std.math.mul(u64, mib, bytes_per_mib) catch error.InvalidValue;
}

/// Removes the file at `path` if there is one, before an object is written there. The file may be a hard link of an
/// object rustc keeps in its incremental directory (it links them there and back), and writing into it would change
/// that object as well.
pub fn unlinkOutput(io: std.Io, path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

const mark_data = "zrust-object-cache-llvm-mark\n";

pub const Cache = struct {
    dir: std.Io.Dir,
    salt: Digest,
    max_bytes: u64,
    hits: std.atomic.Value(usize) = .init(0),
    misses: std.atomic.Value(usize) = .init(0),
    stored: std.atomic.Value(usize) = .init(0),

    /// Opens the cache at `path`, creating the directory if need be. Null when it can be neither opened nor created:
    /// the build goes on without it.
    pub fn open(io: std.Io, path: []const u8, process_salt: Digest, max_bytes: u64) ?Cache {
        const dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } }) catch return null;
        return .{ .dir = dir, .salt = process_salt, .max_bytes = max_bytes };
    }

    pub fn close(cache: *Cache, io: std.Io) void {
        cache.dir.close(io);
    }

    /// Copies the entry of `module_key` to `out_path`. False, a miss, when there is none or it cannot be copied.
    pub fn fetch(cache: *Cache, io: std.Io, module_key: *const Key, out_path: []const u8) bool {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, module_key);
        unlinkOutput(io, out_path);
        const cwd = std.Io.Dir.cwd();
        const cloned = if (cloneFile(cache.dir, name, cwd, out_path)) |_| dated: {
            // A clone carries the times of its source, and the object of this build is dated now, not to the build that
            // stored it, for whatever compares the times of files. One that cannot be dated gives way to a copy.
            cwd.setTimestampsNow(io, out_path, .{}) catch {
                unlinkOutput(io, out_path);
                break :dated false;
            };
            break :dated true;
        } else |_| false;
        if (!cloned) cache.dir.copyFile(name, cwd, out_path, io, .{}) catch {
            _ = cache.misses.fetchAdd(1, .monotonic);
            return false;
        };
        // The time of the last use, which trimming goes by. Losing it only makes the entry look older.
        // Zig 0.17.1's std panics on Windows here (`dirSetTimestamps` is still a TODO), so the touch is skipped there.
        if (comptime builtin.os.tag != .windows) {
            cache.dir.setTimestampsNow(io, name, .{}) catch {};
        }
        _ = cache.hits.fetchAdd(1, .monotonic);
        return true;
    }

    /// A native miss followed by an LLVM lookup is one unit, even if both keys miss.
    pub fn fetchFallback(cache: *Cache, io: std.Io, module_key: *const Key, out_path: []const u8) bool {
        _ = cache.misses.fetchSub(1, .monotonic);
        return cache.fetch(io, module_key, out_path);
    }

    /// Whether `mark` left the entry of `module_key`. Refreshes its time of use, as a hit does.
    pub fn marked(cache: *Cache, io: std.Io, module_key: *const Key) bool {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, module_key);
        _ = cache.dir.statFile(io, name, .{}) catch return false;
        if (comptime builtin.os.tag != .windows) {
            cache.dir.setTimestampsNow(io, name, .{}) catch {};
        }
        return true;
    }

    /// Leaves a small entry under `module_key` that says only that it is there. Only its existence is read, so a
    /// reader racing the write is not misled by a partial file; one that cannot be written is skipped.
    pub fn mark(cache: *Cache, io: std.Io, module_key: *const Key) void {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, module_key);
        cache.dir.writeFile(io, .{ .sub_path = name, .data = mark_data }) catch |first| {
            if (first != error.FileNotFound) return;
            cache.dir.createDirPath(io, name[0..fanout_digits]) catch return;
            cache.dir.writeFile(io, .{ .sub_path = name, .data = mark_data }) catch return;
        };
        _ = cache.stored.fetchAdd(1, .monotonic);
    }

    /// The answer `remember` left for `question`. Null when there is none, or it is not whole. Refreshes its time of
    /// use, as a hit does. Not counted as a hit or miss: those count units.
    pub fn recall(cache: *Cache, io: std.Io, question: *const Key) ?Digest {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, question);
        var bytes: [memo_len + 1]u8 = undefined;
        const read = cache.dir.readFile(io, name, &bytes) catch return null;
        if (read.len != memo_len) return null;
        const answer: Digest = read[0..Hash.digest_length].*;
        if (!std.mem.eql(u8, read, &memoBytes(question, &answer))) return null;
        if (comptime builtin.os.tag != .windows) {
            cache.dir.setTimestampsNow(io, name, .{}) catch {};
        }
        return answer;
    }

    /// Leaves `answer` for `question`; skipped if it cannot be written. Trimmed like any entry.
    pub fn remember(cache: *Cache, io: std.Io, question: *const Key, answer: *const Digest) void {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, question);
        const bytes = memoBytes(question, answer);
        cache.dir.writeFile(io, .{ .sub_path = name, .data = &bytes }) catch |first| {
            if (first != error.FileNotFound) return;
            cache.dir.createDirPath(io, name[0..fanout_digits]) catch return;
            cache.dir.writeFile(io, .{ .sub_path = name, .data = &bytes }) catch return;
        };
    }

    /// A fetched object whose helper set could not be recovered is unusable. Report it as a miss.
    pub fn rejectHit(cache: *Cache) void {
        _ = cache.hits.fetchSub(1, .monotonic);
        _ = cache.misses.fetchAdd(1, .monotonic);
    }

    /// Copies the object file at `out_path`, just compiled, into the cache as the entry of `module_key`.
    pub fn store(cache: *Cache, io: std.Io, module_key: *const Key, out_path: []const u8) void {
        var name_buffer: [entry_name_len]u8 = undefined;
        const name = entryName(&name_buffer, module_key);
        const cwd = std.Io.Dir.cwd();
        cloneFile(cwd, out_path, cache.dir, name) catch |first| stored: {
            if (first == error.FileNotFound) {
                // The first entry under these digits: their directory is not there yet.
                cache.dir.createDirPath(io, name[0..fanout_digits]) catch {};
                if (cloneFile(cwd, out_path, cache.dir, name)) |_| break :stored else |_| {}
            }
            // No clone to be had, or an entry of that name is there already, which a copy replaces.
            cwd.copyFile(out_path, cache.dir, name, io, .{ .make_path = true }) catch return;
        };
        _ = cache.stored.fetchAdd(1, .monotonic);
    }

    /// Trims the cache (`trim`), unless a process did within `trim_interval_s`: the cache may grow past its limit by
    /// what is stored in that time.
    pub fn trimIfDue(cache: *Cache, io: std.Io, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        if (cache.dir.statFile(io, trim_stamp, .{})) |stat| {
            const age_s = stat.mtime.durationTo(std.Io.Timestamp.now(io, .real)).toSeconds();
            // A stamp from the future, as after the clock was set back, says nothing of when the cache was walked.
            if (age_s >= 0 and age_s < trim_interval_s) return;
        } else |_| {}
        // Stamped before the walk, so that the processes of a build that end together do not all walk. Written rather
        // than touched: setting times is what Zig 0.17.1's std cannot do on Windows (`fetch`).
        cache.dir.writeFile(io, .{ .sub_path = trim_stamp, .data = trim_stamp }) catch {};
        try cache.trim(io, gpa);
    }

    /// Removes the least recently used entries while the cache holds more than `max_bytes`, down to `trim_to_percent`
    /// of it. Entries another process removes or adds meanwhile are simply missed or kept.
    pub fn trim(cache: *Cache, io: std.Io, gpa: std.mem.Allocator) error{OutOfMemory}!void {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const Entry = struct { name: []const u8, size: u64, used: i96 };
        var entries: std.ArrayList(Entry) = .empty;
        var total: u64 = 0;
        var walker = try cache.dir.walk(arena);
        defer walker.deinit();
        while (walker.next(io) catch null) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, entry_extension)) continue;
            const stat = entry.dir.statFile(io, entry.basename, .{}) catch continue;
            try entries.append(arena, .{ .name = try arena.dupe(u8, entry.path), .size = stat.size, .used = stat.mtime.nanoseconds });
            total += stat.size;
        }
        if (total <= cache.max_bytes) return;

        std.mem.sort(Entry, entries.items, {}, struct {
            fn older(_: void, a: Entry, b: Entry) bool {
                return a.used < b.used;
            }
        }.older);
        const goal = cache.max_bytes / 100 * trim_to_percent;
        for (entries.items) |entry| {
            if (total <= goal) break;
            cache.dir.deleteFile(io, entry.name) catch continue;
            total -= entry.size;
        }
    }
};

const CloneError = error{
    /// `source` is not there, or the directory `dest` goes in is not.
    FileNotFound,
    /// No clones on this OS or file system, `dest` exists, or anything else: the caller copies instead.
    Unavailable,
};

/// Makes `dest` a copy-on-write clone of `source`, where the OS and the file system can: macOS on APFS, within one
/// volume. One call that copies no data, where a copy opens the object just written, writes it again under a temporary
/// name and renames it. The clone shares the blocks of its source from the start, so no reader sees part of it; and it
/// is a file of its own, unlike a hard link: writing to either leaves the other as it was. `dest` must not exist.
pub fn cloneFile(source_dir: std.Io.Dir, source: []const u8, dest_dir: std.Io.Dir, dest: []const u8) CloneError!void {
    if (comptime !builtin.os.tag.isDarwin()) return error.Unavailable;
    const source_z = std.posix.toPosixPath(source) catch return error.Unavailable;
    const dest_z = std.posix.toPosixPath(dest) catch return error.Unavailable;
    const result = darwin.clonefileat(source_dir.handle, &source_z, dest_dir.handle, &dest_z, 0);
    return switch (std.c.errno(result)) {
        .SUCCESS => {},
        .NOENT => error.FileNotFound,
        else => error.Unavailable,
    };
}

/// clonefile(2), which Zig 0.17.1's std does not declare.
const darwin = struct {
    extern "c" fn clonefileat(source_dir: std.posix.fd_t, source: [*:0]const u8, dest_dir: std.posix.fd_t, dest: [*:0]const u8, flags: u32) c_int;
};

const entry_name_len = fanout_digits + 1 + @typeInfo(Key).array.len + entry_extension.len;

/// `ab/abcdef….o` for the key `abcdef…`.
fn entryName(buffer: *[entry_name_len]u8, module_key: *const Key) []const u8 {
    return std.fmt.bufPrint(buffer, "{s}{s}{s}{s}", .{
        module_key[0..fanout_digits],
        std.fs.path.sep_str,
        module_key,
        entry_extension,
    }) catch unreachable;
}

const testing = std.testing;

test "a key depends on the module and on everything in the salt, and on nothing else" {
    const base = salt("program", "library", "22.1.8", "llvm", "obj");
    const module = "{\"magic\":\"ZRMIR\",\"version\":12}";
    // The same inputs make the same key, in this process and in any other: the key is a pure function of them.
    try testing.expectEqualStrings(&key(&base, module), &key(&salt("program", "library", "22.1.8", "llvm", "obj"), module));
    // A file name: lowercase hex digits only.
    for (key(&base, module)) |digit| try testing.expect(std.ascii.isDigit(digit) or (digit >= 'a' and digit <= 'f'));
    const others = [_]Digest{
        salt("program2", "library", "22.1.8", "llvm", "obj"),
        salt("program", "library2", "22.1.8", "llvm", "obj"),
        salt("program", "library", "22.1.9", "llvm", "obj"),
        salt("program", "library", "22.1.8", "auto", "obj"),
        salt("program", "library", "22.1.8", "llvm", "llvm-ir"),
        // The parts are delimited: moving a byte from one to the next is another salt.
        salt("progra", "mlibrary", "22.1.8", "llvm", "obj"),
    };
    for (others) |other| try testing.expect(!std.mem.eql(u8, &key(&base, module), &key(&other, module)));
    try testing.expect(!std.mem.eql(u8, &key(&base, module), &key(&base, module ++ " ")));
}

test "strict native cache identity is disjoint from every LLVM-capable namespace" {
    const program = "native executable bytes";
    const module = "{\"magic\":\"ZRMIR\",\"version\":12}";
    const base = nativeSalt(program, "obj");
    try testing.expectEqual(key(&base, module), key(&nativeSalt(program, "obj"), module));
    const other = [_]Digest{
        autoNativeSalt(program, "obj"),
        nativeSalt(program ++ "rebuilt", "obj"),
        nativeSalt(program, "obj+helpers"),
        nativeSalt(program, "llvm-ir"),
        salt(program, "library", "22.1.8", "auto", "obj"),
        salt(program, "library", "22.1.8", "llvm", "obj"),
        salt(program, "library", "22.1.8", "zjit", "obj"),
        salt(program, "", "", "zjit", "obj"),
    };
    for (other) |digest| try testing.expect(!std.mem.eql(u8, &key(&base, module), &key(&digest, module)));
    try testing.expect(!std.mem.eql(u8, &key(&base, module), &key(&base, module ++ " edited")));
}

test peekOptLevel {
    try testing.expectEqualStrings("none", peekOptLevel("{\"magic\":\"ZRMIR\",\"target\":{},\"opt_level\":\"none\",\"x\":1}").?);
    try testing.expectEqualStrings("aggressive", peekOptLevel("{\"opt_level\":\"aggressive\"}").?);
    try testing.expectEqual(null, peekOptLevel("{\"magic\":\"ZRMIR\"}"));
    try testing.expectEqual(null, peekOptLevel("{\"opt_level\":\"none"));
    const padding: [peek_window]u8 = @splat('x');
    const far = "{\"pad\":\"" ++ padding ++ "\",\"opt_level\":\"none\"}";
    try testing.expectEqual(null, peekOptLevel(far));
}

test maxBytes {
    try testing.expectEqual(default_max_mib * bytes_per_mib, try maxBytes(null));
    try testing.expectEqual(default_max_mib * bytes_per_mib, try maxBytes(""));
    try testing.expectEqual(5 * bytes_per_mib, try maxBytes("5"));
    try testing.expectError(error.InvalidValue, maxBytes("0"));
    try testing.expectError(error.InvalidValue, maxBytes("-1"));
    try testing.expectError(error.InvalidValue, maxBytes("lots"));
    try testing.expectError(error.InvalidValue, maxBytes("99999999999999999999"));
}

test "a stored object is fetched again, and a missing one is a miss" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const cache_path = try std.fs.path.join(testing.allocator, &.{ root, "cache" });
    defer testing.allocator.free(cache_path);
    const built = try std.fs.path.join(testing.allocator, &.{ root, "built.o" });
    defer testing.allocator.free(built);
    const fetched = try std.fs.path.join(testing.allocator, &.{ root, "fetched.o" });
    defer testing.allocator.free(fetched);

    var cache = Cache.open(io, cache_path, salt("p", "h", "l", "llvm", "obj"), bytes_per_mib).?;
    defer cache.close(io);
    const module_key = key(&cache.salt, "module");
    try testing.expect(!cache.fetch(io, &module_key, fetched));

    try tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "object bytes" });
    cache.store(io, &module_key, built);
    try testing.expect(cache.fetch(io, &module_key, fetched));
    const bytes = try tmp.dir.readFileAlloc(io, "fetched.o", testing.allocator, .unlimited);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("object bytes", bytes);
    try testing.expectEqual(1, cache.hits.load(.monotonic));
    try testing.expectEqual(1, cache.misses.load(.monotonic));
    try testing.expectEqual(1, cache.stored.load(.monotonic));
    cache.rejectHit();
    try testing.expectEqual(0, cache.hits.load(.monotonic));
    try testing.expectEqual(2, cache.misses.load(.monotonic));
}

test "an LLVM mark is found again and never fetched as an object" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const cache_path = try std.fs.path.join(testing.allocator, &.{ root, "cache" });
    defer testing.allocator.free(cache_path);
    const fetched = try std.fs.path.join(testing.allocator, &.{ root, "fetched.o" });
    defer testing.allocator.free(fetched);

    var cache = Cache.open(io, cache_path, autoNativeSalt("p", "obj"), bytes_per_mib).?;
    defer cache.close(io);
    const mark_key = llvmMarkKey(&cache.salt, "module");
    const object_key = key(&cache.salt, "module");
    try testing.expect(!std.mem.eql(u8, &mark_key, &object_key));
    try testing.expect(!std.mem.eql(u8, &mark_key, &llvmMarkKey(&cache.salt, "module edited")));
    try testing.expect(!std.mem.eql(u8, &mark_key, &llvmMarkKey(&nativeSalt("p", "obj"), "module")));
    try testing.expect(!cache.marked(io, &mark_key));
    cache.mark(io, &mark_key);
    try testing.expect(cache.marked(io, &mark_key));
    try testing.expectEqual(1, cache.stored.load(.monotonic));
    // The mark is not the module's object: the object key still misses.
    try testing.expect(!cache.fetch(io, &object_key, fetched));
    // Marking twice is harmless.
    cache.mark(io, &mark_key);
    try testing.expect(cache.marked(io, &mark_key));
}

test "trimming removes the least recently used entries first" {
    // The test sets last-use times with setTimestamps. Zig 0.17.1's std panics on that on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const cache_path = try std.fs.path.join(testing.allocator, &.{ root, "cache" });
    defer testing.allocator.free(cache_path);
    const built = try std.fs.path.join(testing.allocator, &.{ root, "built.o" });
    defer testing.allocator.free(built);

    const entry_size = 1000;
    // Room for two entries and a half: the third one stored pushes the cache past its limit.
    var cache = Cache.open(io, cache_path, salt("p", "h", "l", "llvm", "obj"), entry_size * 5 / 2).?;
    defer cache.close(io);
    const zeros: [entry_size]u8 = @splat(0);
    try tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = &zeros });
    const keys = [_]Key{ key(&cache.salt, "a"), key(&cache.salt, "b"), key(&cache.salt, "c") };
    for (&keys, 0..) |*module_key, age| {
        cache.store(io, module_key, built);
        // Oldest first, a second apart, whatever the resolution of the file system's clock.
        var name_buffer: [entry_name_len]u8 = undefined;
        const seconds: i96 = @intCast(keys.len - age);
        try cache.dir.setTimestamps(io, entryName(&name_buffer, module_key), .{
            .access_timestamp = .now,
            .modify_timestamp = .{ .new = .{ .nanoseconds = (std.Io.Timestamp.now(io, .real).nanoseconds - seconds * std.time.ns_per_s) } },
        });
    }
    try cache.trim(io, testing.allocator);
    // The goal is 80% of 2,500 bytes, 2,000: removing the oldest entry is enough, and the two newer ones stay.
    const fetched = try std.fs.path.join(testing.allocator, &.{ root, "fetched.o" });
    defer testing.allocator.free(fetched);
    try testing.expect(!cache.fetch(io, &keys[0], fetched));
    try testing.expect(cache.fetch(io, &keys[1], fetched));
    try testing.expect(cache.fetch(io, &keys[2], fetched));
}

test "an object written over a hard link leaves the other name alone" {
    // Zig 0.17.1's std returns OperationUnsupported for hard links on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const out = try std.fs.path.join(testing.allocator, &.{ root, "unit.o" });
    defer testing.allocator.free(out);

    // As rustc leaves it: the incremental directory's copy of an object and the output path are one file.
    try tmp.dir.writeFile(io, .{ .sub_path = "saved.o", .data = "previous object" });
    try tmp.dir.hardLink("saved.o", tmp.dir, "unit.o", io, .{});
    unlinkOutput(io, out);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = "new object" });

    const saved = try tmp.dir.readFileAlloc(io, "saved.o", testing.allocator, .unlimited);
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings("previous object", saved);
}

/// A cache in a temporary directory, for a test.
const TestCache = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    cache: Cache,

    fn init(max_bytes: u64) !TestCache {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena.allocator());
        const cache_path = try std.fs.path.join(arena.allocator(), &.{ root, "cache" });
        const cache = Cache.open(testing.io, cache_path, salt("p", "h", "l", "llvm", "obj"), max_bytes) orelse return error.CacheNotOpened;
        return .{ .tmp = tmp, .arena = arena, .root = root, .cache = cache };
    }

    fn deinit(self: *TestCache) void {
        self.cache.close(testing.io);
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The path of the file `name` next to the cache, which the cache takes its paths relative to the working directory.
    fn path(self: *TestCache, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn read(self: *TestCache, name: []const u8) ![]const u8 {
        return self.tmp.dir.readFileAlloc(testing.io, name, self.arena.allocator(), .unlimited);
    }

    /// How many of `keys` the cache holds.
    fn held(self: *TestCache, keys: []const Key) !usize {
        const fetched = try self.path("held.o");
        var count: usize = 0;
        for (keys) |*module_key| count += @intFromBool(self.cache.fetch(testing.io, module_key, fetched));
        return count;
    }

    /// Dates the file `name` of the cache directory `seconds` back.
    fn age(self: *TestCache, name: []const u8, seconds: i96) !std.Io.Timestamp {
        const then: std.Io.Timestamp = .{ .nanoseconds = std.Io.Timestamp.now(testing.io, .real).nanoseconds - seconds * std.time.ns_per_s };
        try self.cache.dir.setTimestamps(testing.io, name, .{ .access_timestamp = .now, .modify_timestamp = .{ .new = then } });
        return then;
    }
};

test "an object from the cache and its entry are files of their own" {
    const io = testing.io;
    var t: TestCache = try .init(bytes_per_mib);
    defer t.deinit();
    const module_key = key(&t.cache.salt, "module");

    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "object bytes" });
    t.cache.store(io, &module_key, try t.path("built.o"));
    // Written in place, as by a tool that edits an object file: the entry is no hard link of the object stored.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "changed since" });
    try testing.expect(t.cache.fetch(io, &module_key, try t.path("first.o")));
    try testing.expectEqualStrings("object bytes", try t.read("first.o"));
    // Nor is the object taken from the cache a hard link of its entry.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "first.o", .data = "changed too" });
    try testing.expect(t.cache.fetch(io, &module_key, try t.path("second.o")));
    try testing.expectEqualStrings("object bytes", try t.read("second.o"));
}

test cloneFile {
    const io = testing.io;
    var t: TestCache = try .init(bytes_per_mib);
    defer t.deinit();
    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "object bytes" });

    cloneFile(t.tmp.dir, "built.o", t.tmp.dir, "clone.o") catch |err| switch (err) {
        // Another OS, or a file system without clones: the cache copies there, which the other tests cover.
        error.Unavailable => return error.SkipZigTest,
        error.FileNotFound => return err,
    };
    try testing.expectEqualStrings("object bytes", try t.read("clone.o"));
    // What `store` tells apart: a directory to make, and an entry to replace.
    try testing.expectError(error.FileNotFound, cloneFile(t.tmp.dir, "built.o", t.tmp.dir, "missing/clone.o"));
    try testing.expectError(error.FileNotFound, cloneFile(t.tmp.dir, "missing.o", t.tmp.dir, "other.o"));
    try testing.expectError(error.Unavailable, cloneFile(t.tmp.dir, "built.o", t.tmp.dir, "clone.o"));
}

test "storing a key again replaces its entry" {
    const io = testing.io;
    var t: TestCache = try .init(bytes_per_mib);
    defer t.deinit();
    const module_key = key(&t.cache.salt, "module");

    // An entry that is not what the module compiles to, as a damaged one: the next object stored takes its place.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "damaged.o", .data = "damaged" });
    t.cache.store(io, &module_key, try t.path("damaged.o"));
    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "object bytes" });
    t.cache.store(io, &module_key, try t.path("built.o"));
    try testing.expect(t.cache.fetch(io, &module_key, try t.path("fetched.o")));
    try testing.expectEqualStrings("object bytes", try t.read("fetched.o"));
    try testing.expectEqual(2, t.cache.stored.load(.monotonic));
}

test "an object from the cache is dated now, not when its entry was stored" {
    // The test sets last-use times with setTimestamps. Zig 0.17.1's std panics on that on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var t: TestCache = try .init(bytes_per_mib);
    defer t.deinit();
    const module_key = key(&t.cache.salt, "module");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = "object bytes" });
    t.cache.store(io, &module_key, try t.path("built.o"));
    var name_buffer: [entry_name_len]u8 = undefined;
    const name = entryName(&name_buffer, &module_key);
    const stored_at = try t.age(name, std.time.s_per_hour);

    try testing.expect(t.cache.fetch(io, &module_key, try t.path("fetched.o")));
    const fetched = try t.tmp.dir.statFile(io, "fetched.o", .{});
    try testing.expect(fetched.mtime.nanoseconds > stored_at.nanoseconds);
    // The hit is the entry's last use.
    const entry = try t.cache.dir.statFile(io, name, .{});
    try testing.expect(entry.mtime.nanoseconds > stored_at.nanoseconds);
}

test "the cache is trimmed once in a while, not by every process that stored" {
    // The test sets the time of the last trim with setTimestamps. Zig 0.17.1's std panics on that on Windows.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    const entry_size = 1000;
    // Room for two entries and a half, trimmed to two (80%).
    var t: TestCache = try .init(entry_size * 5 / 2);
    defer t.deinit();
    const zeros: [entry_size]u8 = @splat(0);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "built.o", .data = &zeros });
    const built = try t.path("built.o");
    const keys = [_]Key{ key(&t.cache.salt, "a"), key(&t.cache.salt, "b"), key(&t.cache.salt, "c"), key(&t.cache.salt, "d"), key(&t.cache.salt, "e") };

    // Never trimmed before: the first process to store does.
    for (keys[0..3]) |*module_key| t.cache.store(io, module_key, built);
    try t.cache.trimIfDue(io, testing.allocator);
    try testing.expectEqual(2, try t.held(&keys));

    // Trimmed a moment ago: the next ones leave the cache past its limit.
    for (keys[3..]) |*module_key| t.cache.store(io, module_key, built);
    try t.cache.trimIfDue(io, testing.allocator);
    try testing.expectEqual(4, try t.held(&keys));

    // Until the last trim is `trim_interval_s` old.
    const last = try t.age(trim_stamp, trim_interval_s + 1);
    try t.cache.trimIfDue(io, testing.allocator);
    try testing.expectEqual(2, try t.held(&keys));
    const stamp = try t.cache.dir.statFile(io, trim_stamp, .{});
    try testing.expect(stamp.mtime.nanoseconds > last.nanoseconds);
}
