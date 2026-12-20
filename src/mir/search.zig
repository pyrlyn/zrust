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

pub fn freeze(arena: Allocator, io: std.Io, dir: Bytes, paths: []Bytes, parser: Exclude, leaf: ?*const Binding, hash: ?*cache.Hasher) !Bytes {
    const deps = try Path.join(arena, &.{ dir, "deps" });
    try Dir.createDirAbsolute(io, deps, .fromMode(0o700));
    std.mem.sort(Bytes, paths, {}, @import("adapter_key.zig").lessThan);
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var metadata = false;
    var archive = false;
    for (paths) |input| {
        if (eql(u8, input, parser.rlib) or (parser.rmeta != null and eql(u8, input, parser.rmeta.?))) continue;
        const name = Path.basename(input);
        if ((try names.getOrPut(arena, name)).found_existing) return error.AmbiguousNativeArtifact;
        const path = if (leaf != null and (eql(u8, input, leaf.?.logical) or eql(u8, input, leaf.?.rlib))) blk: {
            const dest = try Path.join(arena, &.{ deps, name });
            const meta = eql(u8, input, leaf.?.logical);
            if (meta) metadata = true else archive = true;
            try materialize(io, dest, if (meta) leaf.?.metadata else leaf.?.archive, 0o600);
            break :blk dest;
        } else try copyArtifact(arena, io, input, deps, name);
        if (hash) |h| h.external(input, try hashFile(io, Dir.cwd(), path));
    }
    if (leaf) |l| {
        // Adapter inputs come from complete Cargo artifact messages.
        // A compiler search path may omit one or both explicit files
        // when Cargo partitions the output directories by package.
        if (hash != null and !(metadata and archive)) return error.MissingNativeArtifact;
        if (!metadata) try materialize(io, try Path.join(arena, &.{ deps, Path.basename(l.logical) }), l.metadata, 0o600);
        if (!archive) try materialize(io, try Path.join(arena, &.{ deps, Path.basename(l.rlib) }), l.archive, 0o600);
    }
    return deps;
}
