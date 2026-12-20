//! Session-local digests for settled compiler binaries and Cargo artifacts.
//! Source files, manifests, receipts and directory listings stay live.
const std = @import("std");
const Stamp = @import("../object_cache.zig").Stamp;
const Fingerprint = @import("../frontend_cache.zig").Fingerprint;
const hashFile = @import("../cargo_set.zig").hashFile;
const Dir = std.Io.Dir;

pub const Memo = struct {
    const Entry = struct { stamp: Stamp, digest: Fingerprint };
    arena: std.mem.Allocator,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,
    hits: usize = 0,

    pub fn digest(memo: ?*Memo, io: std.Io, path: []const u8, stamp: Stamp) !Fingerprint {
        const self = memo orelse return hashFile(io, Dir.cwd(), path);
        // Never memoize a digest calculated in the file's own clock tick.
        if (!stamp.settled(std.Io.Timestamp.now(io, .real).nanoseconds))
            return hashFile(io, Dir.cwd(), path);
        if (self.entries.get(path)) |entry| {
            if (std.meta.eql(stamp, entry.stamp)) {
                self.hits += 1;
                return entry.digest;
            }
        }
        const content = try hashFile(io, Dir.cwd(), path);
        const after = Stamp.of(io, path) orelse return error.ChangedInputs;
        if (!std.meta.eql(stamp, after)) return error.ChangedInputs;
        const slot = try self.entries.getOrPut(self.arena, path);
        if (!slot.found_existing) slot.key_ptr.* = try self.arena.dupe(u8, path);
        slot.value_ptr.* = .{ .stamp = stamp, .digest = content };
        return content;
    }
};
