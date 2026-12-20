//! Library imports come from a checked shim stream. The caller names a
//! contract, never a file, linker name or address to call.
const std = @import("std");
const zrmir = @import("../zrmir.zig");
const native = @import("native.zig");
const Message = @import("../cargo_set.zig").Message;
const eql = std.mem.eql;

pub const Mode = enum {
    parser,
    core_char,

    pub fn parse(value: []const u8) !Mode {
        if (eql(u8, value, "parser::is_rust_whitespace")) return .parser;
        if (eql(u8, value, "core-char")) return .core_char;
        return error.UnknownNativeImport;
    }
};

const Source = struct { path: []const u8, hash: [32]u8 };

pub const Bindings = struct {
    symbols: [3]?u32 = @splat(null),
    source: ?Source = null,
    replacement: ?@import("dependency.zig").Binding = null,
    messages: []const u8,
    rustc: []const []const u8,
    cache: ?native.Cache,

    pub fn slot(b: *const Bindings, symbol: usize) ?native.Slot {
        for (b.symbols, 0..) |id, i| if (id != null and id.? == symbol) return @fromBackingInt(@intCast(i));
        return null;
    }

    pub fn count(b: *const Bindings) usize {
        return if (b.source != null) 1 else 2;
    }

    // Cargo's JSON messages and the shim's private text records can interleave.
    pub fn parse(b: *Bindings, arena: std.mem.Allocator, mode: Mode) ![]const u8 {
        var dump: ?[]const u8 = null;
        var lines = std.mem.tokenizeScalar(u8, b.messages, '\n');
        while (lines.next()) |line| {
            if (line[0] == '{') continue;
            if (std.mem.startsWith(u8, line, "zrust-mir ")) {
                if (dump != null) return error.DuplicateMir;
                dump = line;
                continue;
            }
            var fields = std.mem.splitScalar(u8, line, ' ');
            if (!eql(u8, fields.first(), "zrust-import")) return error.InvalidNativeImport;
            const index = try std.fmt.parseInt(usize, fields.next() orelse return error.InvalidNativeImport, 10);
            const symbol = try std.fmt.parseInt(u32, fields.next() orelse return error.InvalidNativeImport, 10);
            const hex = fields.next() orelse return error.InvalidNativeImport;
            if (index >= b.symbols.len or b.symbols[index] != null or b.slot(symbol) != null)
                return error.InvalidNativeImport;
            if (index == @backingInt(native.Slot.parser)) {
                if (mode != .parser or hex.len == 0) return error.InvalidNativeImport;
                const hash = fields.next() orelse return error.InvalidNativeImport;
                if (hash.len != 64) return error.InvalidNativeImport;
                const native_link = fields.next() orelse return error.InvalidNativeImport;
                if (eql(u8, native_link, "1")) {
                    if (b.cache != null) return error.UntrackedNativeLink;
                } else if (!eql(u8, native_link, "0")) return error.InvalidNativeImport;
                var source: Source = .{ .path = try std.fmt.hexToBytes(try arena.alloc(u8, hex.len / 2), hex), .hash = undefined };
                _ = try std.fmt.hexToBytes(&source.hash, hash);
                b.source = source;
            } else if (mode != .core_char or !eql(u8, hex, "-")) return error.InvalidNativeImport;
            if (fields.next() != null) return error.InvalidNativeImport;
            b.symbols[index] = symbol;
        }
        for (b.symbols, 0..) |id, i| {
            const required = (i == @backingInt(native.Slot.parser)) == (mode == .parser);
            if (required != (id != null)) return error.MissingNativeImport;
        }
        return dump orelse error.MissingMir;
    }

    pub fn open(b: *const Bindings, arena: std.mem.Allocator, io: std.Io, m: *const zrmir.schema.Module, diag: *zrmir.Diagnostic) !native.Library {
        const artifact = if (b.source) |source|
            try b.parserArtifact(arena, io, source, m.symbols[b.symbols[0].?].name)
        else
            null;
        return native.Library.open(arena, io, b.rustc, artifact, b.cache, diag);
    }

    // With pipelining rustc can see only metadata while the upstream rlib
    // is still being written. Pair the files using the same completed Cargo
    // artifact and the path rustc actually used. Never search target by name.
    fn parserArtifact(b: *const Bindings, arena: std.mem.Allocator, io: std.Io, source: Source, symbol: []const u8) !native.Artifact {
        const cwd = std.Io.Dir.cwd();
        // A private build must be the exact metadata selected by rustc.
        // Its logical name still identifies a unique Cargo artifact.
        const logical = if (b.replacement) |dep| blk: {
            if (!eql(u8, source.path, dep.emitted)) return error.StaleNativeArtifact;
            break :blk dep.logical;
        } else source.path;
        const path = try cwd.realPathFileAlloc(io, logical, arena);
        const metadata = std.mem.endsWith(u8, path, ".rmeta");
        if (!metadata and !std.mem.endsWith(u8, path, ".rlib")) return error.InvalidNativeArtifact;
        var selected: ?native.Artifact = null;
        var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
        var inputs: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeScalar(u8, b.messages, '\n');
        while (lines.next()) |line| {
            if (line[0] != '{') continue;
            const msg = try std.json.parseFromSliceLeaky(Message, arena, line, .{ .ignore_unknown_fields = true });
            if (b.cache != null and eql(u8, msg.reason, "build-script-executed")) {
                // Cargo does not report the bytes behind arbitrary native link directives.
                const link = try std.json.parseFromSliceLeaky(struct {
                    linked_libs: []const []const u8,
                    linked_paths: []const []const u8,
                }, arena, line, .{ .ignore_unknown_fields = true });
                if (link.linked_libs.len != 0 or link.linked_paths.len != 0) return error.UntrackedNativeLink;
            }
            if (!eql(u8, msg.reason, "compiler-artifact")) continue;
            var rlib: ?[]const u8 = null;
            var rmeta: ?[]const u8 = null;
            for (msg.filenames) |file| {
                if (std.mem.endsWith(u8, file, ".rlib")) {
                    if (rlib != null) return error.AmbiguousNativeArtifact;
                    rlib = file;
                    try dirs.put(arena, std.fs.path.dirname(file) orelse return error.InvalidNativeArtifact, {});
                } else if (std.mem.endsWith(u8, file, ".rmeta")) {
                    if (rmeta != null) return error.AmbiguousNativeArtifact;
                    rmeta = file;
                }
            }
            if (rlib == null and b.cache != null and isProcMacro(msg.target.kind)) {
                // Cargo reports a proc-macro as a dylib alone. The adapter compiles against a snapshot of the inputs,
                // so a parser that expands one must find it there.
                for (msg.filenames) |file| {
                    if (std.mem.endsWith(u8, file, ".dylib") or std.mem.endsWith(u8, file, ".so")) try inputs.append(arena, file);
                }
            }
            const archive = rlib orelse continue;
            if (b.cache != null) {
                try inputs.append(arena, archive);
                if (rmeta) |meta| try inputs.append(arena, meta);
            }
            if (!eql(u8, msg.target.name, "parser") or msg.package_id.len == 0 or msg.executable != null) continue;
            for (msg.target.kind) |kind| {
                if (eql(u8, kind, "lib") or eql(u8, kind, "rlib")) break;
            } else continue;
            const seen = if (metadata) rmeta orelse continue else archive;
            if (!eql(u8, path, try cwd.realPathFileAlloc(io, seen, arena))) continue;
            if (selected != null) return error.AmbiguousNativeArtifact;
            selected = .{ .rlib = archive, .rmeta = rmeta, .dirs = &.{}, .symbol = symbol, .hash = source.hash, .metadata = metadata };
        }
        var artifact = selected orelse return error.MissingNativeArtifact;
        artifact.dirs = dirs.keys();
        artifact.inputs = inputs.items;
        artifact.replacement = b.replacement;
        return artifact;
    }
};

fn isProcMacro(kinds: []const []const u8) bool {
    for (kinds) |kind| {
        if (std.mem.eql(u8, kind, "proc-macro")) return true;
    }
    return false;
}
