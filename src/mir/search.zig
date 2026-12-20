//! Both rustc consumers and the adapter must resolve a single version
//! of each crate. Search order alone cannot exclude a stale Cargo pair.
const std = @import("std");
const cache = @import("../frontend_cache.zig");
const cloneFile = @import("../object_cache.zig").cloneFile;
const hashFile = @import("../cargo_set.zig").hashFile;
const materialize = @import("adapter_store.zig").materialize;
const Binding = @import("dependency.zig").Binding;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.mem.eql;
const Path = std.fs.path;

pub fn copyArtifact(arena: Allocator, io: std.Io, path: []const u8, dir: []const u8, name: []const u8) ![]const u8 {
    const cwd = Dir.cwd();
    const source = try cwd.realPathFileAlloc(io, path, arena);
    const dest = try std.fs.path.join(arena, &.{ dir, name });
    cloneFile(cwd, source, cwd, dest) catch try cwd.copyFile(source, cwd, dest, io, .{});
    const stat = try cwd.statFile(io, dest, .{});
    if (stat.kind != .file or stat.size == 0) return error.InvalidNativeArtifact;
    return dest;
}

const Exclude = struct { rlib: Bytes, rmeta: ?Bytes };

pub fn freeze(arena: Allocator, io: std.Io, dir: Bytes, paths: []Bytes, parser: Exclude, upstream: []const Binding, hash: ?*cache.Hasher) !Bytes {
    const deps = try Path.join(arena, &.{ dir, "deps" });
    try Dir.createDirAbsolute(io, deps, .fromMode(0o700));
    std.mem.sort(Bytes, paths, {}, @import("adapter_key.zig").lessThan);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var replacements: std.StringHashMapUnmanaged(Bytes) = .empty;
    for (upstream) |dep| {
        for ([_]Bytes{ dep.logical, dep.rlib }, [_]Bytes{ dep.metadata, dep.archive }) |original, bytes| {
            const entry = try replacements.getOrPut(arena, original);
            if (entry.found_existing) return error.AmbiguousNativeArtifact;
            entry.value_ptr.* = bytes;
        }
    }
    for (paths) |input| {
        if (eql(u8, input, parser.rlib) or (parser.rmeta != null and eql(u8, input, parser.rmeta.?))) continue;
        const name = Path.basename(input);
        if ((try names.getOrPut(arena, name)).found_existing) return error.AmbiguousNativeArtifact;
        const path = if (replacements.fetchRemove(input)) |replacement| blk: {
            const dest = try Path.join(arena, &.{ deps, name });
            try materialize(io, dest, replacement.value, 0o600);
            break :blk dest;
        } else try copyArtifact(arena, io, input, deps, name);
        if (hash) |h| h.external(input, try hashFile(io, Dir.cwd(), path));
    }
    // The adapter requires both original paths for every replacement.
    // Package-specific compiler search paths can omit explicit externs.
    if (hash != null and replacements.count() != 0) return error.MissingNativeArtifact;
    var it = replacements.iterator();
    while (it.next()) |entry| {
        const dest = try Path.join(arena, &.{ deps, Path.basename(entry.key_ptr.*) });
        try materialize(io, dest, entry.value_ptr.*, 0o600);
    }
    return deps;
}
