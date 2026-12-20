//! Each cache publishes two payloads together. A reader pins one inode while
//! another process can replace the entry without exposing a partial image.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const Fingerprint = cache.Fingerprint;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;

// Bound allocation even if a length in a damaged entry is arbitrarily large.
const limit = 64 * 1024 * 1024;
const Header = [12 + cache.fingerprint_len]u8;
const Name = [2 * cache.fingerprint_len + 4]u8;

pub const Kind = enum { adapter, mir, warm };
pub const Pair = struct { bytes: []const u8, split: usize };

fn name(kind: Kind, key: Fingerprint) Name {
    const suffix = switch (kind) {
        .adapter => ".zma".*,
        .mir => ".zmc".*,
        .warm => ".zmw".*,
    };
    return std.fmt.bytesToHex(key, .lower) ++ suffix;
}

// Binding the full key and both lengths also detects a valid entry moved to
// another filename, or a changed boundary between the object and the image.
fn header(kind: Kind, key: Fingerprint, object: []const u8, image: []const u8) Header {
    var bytes: Header = undefined;
    bytes[0..4].* = switch (kind) {
        .adapter => "ZMA1".*,
        .mir => "ZMC1".*,
        .warm => "ZMW1".*,
    };
    std.mem.writeInt(u32, bytes[4..8], @intCast(object.len), .little);
    std.mem.writeInt(u32, bytes[8..12], @intCast(image.len), .little);
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(&key);
    hash.update(bytes[0..12]);
    hash.update(object);
    hash.update(image);
    hash.final(bytes[12..]);
    return bytes;
}

// std.Io.File.Stat omits the owner. Check the open descriptor so a path
// replacement cannot change what the permission check applies to.
fn privateStat(fd: std.posix.fd_t, mode: std.posix.mode_t) ?std.c.Stat {
    var st: std.c.Stat = undefined;
    if (std.c.fstat(fd, &st) != 0 or st.uid != std.c.geteuid() or st.mode & 0o7777 != mode) return null;
    return st;
}

pub const Store = struct {
    dir: Dir,

    pub fn open(io: std.Io, path: []const u8) !Store {
        // O_NOFOLLOW only protects the last component, so strip trailing "/." too.
        var base = std.mem.trimEnd(u8, path, "/");
        while (std.mem.endsWith(u8, base, "/.")) base = std.mem.trimEnd(u8, base[0 .. base.len - 2], "/");
        if (base.len == 0) return error.UnsafeAdapterCache;
        const dir = Dir.cwd().createDirPathOpen(io, base, .{
            .permissions = .fromMode(0o700),
            .open_options = .{ .follow_symlinks = false },
        }) catch |err| switch (err) {
            error.NotDir, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied => return error.UnsafeAdapterCache,
            else => return err,
        };
        errdefer dir.close(io);
        _ = privateStat(dir.handle, 0o700) orelse return error.UnsafeAdapterCache;
        return .{ .dir = dir };
    }

    pub fn close(self: Store, io: std.Io) void {
        self.dir.close(io);
    }

    pub fn fetch(self: Store, arena: Allocator, io: std.Io, key: Fingerprint, object: []const u8, image: []const u8) !bool {
        const pair = try self.read(arena, io, .adapter, key) orelse return false;
        defer arena.free(pair.bytes);
        try materialize(io, object, pair.bytes[0..pair.split], 0o600);
        errdefer Dir.cwd().deleteFile(io, object) catch {};
        try materialize(io, image, pair.bytes[pair.split..], 0o700);
        return true;
    }

    pub fn publish(self: Store, arena: Allocator, io: std.Io, key: Fingerprint, object: []const u8, image: []const u8) !void {
        const a = try Dir.cwd().readFileAlloc(io, object, arena, .limited(limit + 1));
        defer arena.free(a);
        const b = try Dir.cwd().readFileAlloc(io, image, arena, .limited(limit + 1));
        defer arena.free(b);
        try self.write(io, .adapter, key, a, b);
    }

    pub fn read(self: Store, arena: Allocator, io: std.Io, kind: Kind, key: Fingerprint) !?Pair {
        const entry = name(kind, key);
        const found = self.dir.statFile(io, &entry, .{ .follow_symlinks = false }) catch return null;
        if (found.kind != .file) return null;
        // A FIFO substituted between stat and open must never stall startup.
        const file: std.Io.File = .{
            .handle = std.posix.openat(self.dir.handle, &entry, .{
                .CLOEXEC = true,
                .NOFOLLOW = true,
                .NONBLOCK = true,
                .NOCTTY = true,
            }, 0) catch return null,
            .flags = .{ .nonblocking = true },
        };
        defer file.close(io);
        const st = privateStat(file.handle, 0o600) orelse return null;
        if (!std.c.S.ISREG(st.mode) or st.nlink > 1) return null;

        var stored: Header = undefined;
        if (try file.readPositionalAll(io, &stored, 0) != stored.len) return null;
        const a: usize = std.mem.readInt(u32, stored[4..8], .little);
        const b: usize = std.mem.readInt(u32, stored[8..12], .little);
        if (a == 0 or b == 0 or a > limit or b > limit or st.size != stored.len + a + b) return null;
        const data = try arena.alloc(u8, a + b);
        if (try file.readPositionalAll(io, data, stored.len) != data.len) return null;
        if (!std.mem.eql(u8, &stored, &header(kind, key, data[0..a], data[a..]))) return null;

        return .{ .bytes = data, .split = a };
    }

    pub fn write(self: Store, io: std.Io, kind: Kind, key: Fingerprint, a: []const u8, b: []const u8) !void {
        if (a.len == 0 or b.len == 0 or a.len > limit or b.len > limit) return error.InvalidAdapterSize;
        const entry = name(kind, key);
        var pending = try self.dir.createFileAtomic(io, &entry, .{ .replace = true, .permissions = .fromMode(0o600) });
        defer pending.deinit(io);
        try pending.file.writeStreamingAll(io, &header(kind, key, a, b));
        try pending.file.writeStreamingAll(io, a);
        try pending.file.writeStreamingAll(io, b);
        try pending.replace(io);
    }
};

fn materialize(io: std.Io, path: []const u8, data: []const u8, mode: std.posix.mode_t) !void {
    const file = try Dir.cwd().createFile(io, path, .{ .exclusive = true, .permissions = .fromMode(mode) });
    defer file.close(io);
    errdefer Dir.cwd().deleteFile(io, path) catch {};
    try file.writeStreamingAll(io, data);
}
