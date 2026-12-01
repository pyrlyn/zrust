//! Reads and writes the binary form of ZRMIR (`docs/ZRMIR.md`, "Binary form"), which the shim hands `zrust-codegen`
//! in a build: the data model of `schema.zig`, its fields in order, without names. `shim/src/binary.rs` writes it.
//! The layout follows the Zig types alone, so the schema stays the one description of both forms:
//!
//! - `bool` and `u8`: one byte; a `[]const u8` is a length and the bytes.
//! - Other integers, the ids of `schema.Id` included: LEB128, signed ones zigzag-encoded. Floats: their bits.
//! - `?T`: a byte, 0 for null, 1 followed by the value. Slices: the length, then the elements. Structs: the fields.
//! - Enums and tagged unions: the name of the tag as a string, then the payload of a union.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diagnostic = @import("Diagnostic.zig");
const schema = @import("schema.zig");

/// What a binary module starts with.
pub const magic = "ZRMIRBIN";

const leb_payload_bits = 7;
const leb_payload_mask = 0x7f;
const leb_continue = 0x80;
const option_none = 0;
const option_some = 1;

/// Whether `input` is in the binary form rather than JSON.
pub fn isBinary(input: []const u8) bool {
    return std.mem.startsWith(u8, input, magic);
}

/// Strict: a tag nobody knows, a value out of range, a byte past the end or one left over is an error. `input` must
/// outlive the module, whose strings and byte strings point into it.
pub fn decode(arena: Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    if (!isBinary(input)) return diagnostic.fail(arena, "not a binary ZRMIR module", .{});
    var reader: Reader = .{ .input = input, .at = magic.len, .arena = arena };
    const header = reader.header() catch |err| return reader.fail(err, diagnostic);
    if (!std.mem.eql(u8, header.magic, schema.magic)) {
        return diagnostic.fail(arena, "not a ZRMIR module: the magic is \"{s}\"", .{header.magic});
    }
    if (header.version != schema.version) {
        return diagnostic.fail(
            arena,
            "ZRMIR version {d} is not supported: this zrust-codegen reads version {d}",
            .{ header.version, schema.version },
        );
    }
    reader.at = magic.len;
    const module = reader.value(schema.Module) catch |err| return reader.fail(err, diagnostic);
    if (reader.at != input.len) {
        return diagnostic.fail(arena, "byte {d}: {d} bytes after the module", .{ reader.at, input.len - reader.at });
    }
    return module;
}

const ReadError = error{ OutOfMemory, Truncated, Overflow, UnknownTag, BadBool, BadOption };

const Reader = struct {
    input: []const u8,
    at: usize,
    arena: Allocator,
    /// The tag that was not recognised, for the message.
    unknown: []const u8 = "",

    fn header(r: *Reader) ReadError!struct { magic: []const u8, version: u32 } {
        const name = try r.value([]const u8);
        const version = try r.value(u32);
        return .{ .magic = name, .version = version };
    }

    fn fail(r: *const Reader, err: ReadError, diagnostic: *Diagnostic) Diagnostic.Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Truncated => diagnostic.fail(r.arena, "byte {d}: the module ends in the middle of a value", .{r.at}),
            error.Overflow => diagnostic.fail(r.arena, "byte {d}: number out of range", .{r.at}),
            error.UnknownTag => diagnostic.fail(r.arena, "byte {d}: unknown tag `{s}`", .{ r.at, r.unknown }),
            error.BadBool => diagnostic.fail(r.arena, "byte {d}: a boolean that is neither 0 nor 1", .{r.at}),
            error.BadOption => diagnostic.fail(r.arena, "byte {d}: an optional value marked neither 0 nor 1", .{r.at}),
        };
    }

    fn byte(r: *Reader) ReadError!u8 {
        if (r.at >= r.input.len) return error.Truncated;
        defer r.at += 1;
        return r.input[r.at];
    }

    fn unsigned(r: *Reader, comptime T: type) ReadError!T {
        var result: T = 0;
        var shift: u32 = 0;
        while (true) {
            const b = try r.byte();
            const payload: T = b & leb_payload_mask;
            if (shift >= @bitSizeOf(T)) {
                if (payload != 0) return error.Overflow;
            } else {
                const shifted = std.math.shlExact(T, payload, @intCast(shift)) catch return error.Overflow;
                result |= shifted;
            }
            if (b & leb_continue == 0) return result;
            shift += leb_payload_bits;
        }
    }

    fn signed(r: *Reader, comptime T: type) ReadError!T {
        const U = std.meta.Int(.unsigned, @bitSizeOf(T));
        const zigzag = try r.unsigned(U);
        const magnitude: T = @bitCast(zigzag >> 1);
        return magnitude ^ -@as(T, @bitCast(zigzag & 1));
    }

    fn bytes(r: *Reader) ReadError![]const u8 {
        const len = try r.unsigned(usize);
        if (len > r.input.len - r.at) return error.Truncated;
        defer r.at += len;
        return r.input[r.at..][0..len];
    }

    fn tag(r: *Reader, comptime T: type) ReadError!T {
        const name = try r.bytes();
        return std.meta.stringToEnum(T, name) orelse {
            r.unknown = name;
            return error.UnknownTag;
        };
    }

    fn value(r: *Reader, comptime T: type) ReadError!T {
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return switch (try r.byte()) {
                0 => false,
                1 => true,
                else => error.BadBool,
            },
            .int => |int| {
                if (T == u8) return r.byte();
                return if (int.signedness == .signed) r.signed(T) else r.unsigned(T);
            },
            .float => {
                const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
                const size = @sizeOf(Bits);
                if (size > r.input.len - r.at) return error.Truncated;
                defer r.at += size;
                return @bitCast(std.mem.readInt(Bits, r.input[r.at..][0..size], .little));
            },
            .optional => |optional| return switch (try r.byte()) {
                option_none => null,
                option_some => try r.value(optional.child),
                else => error.BadOption,
            },
            .pointer => |pointer| {
                comptime std.debug.assert(pointer.size == .slice);
                if (pointer.child == u8) return r.bytes();
                const len = try r.unsigned(usize);
                // Every element takes a byte at least, so a length beyond the input is malformed, not a huge allocation.
                if (len > r.input.len - r.at) return error.Truncated;
                const items = try r.arena.alloc(pointer.child, len);
                for (items) |*item| item.* = try r.value(pointer.child);
                return items;
            },
            .array => |array| {
                var items: T = undefined;
                for (&items) |*item| item.* = try r.value(array.child);
                return items;
            },
            .@"struct" => |info| {
                var result: T = undefined;
                inline for (info.field_names, info.field_types) |name, Field| @field(result, name) = try r.value(Field);
                return result;
            },
            .@"enum" => |info| {
                if (info.mode == .nonexhaustive) return @enumFromInt(try r.unsigned(info.tag_type));
                return r.tag(T);
            },
            .@"union" => |info| {
                const Tag = info.tag_type orelse @compileError("an untagged union in ZRMIR: " ++ @typeName(T));
                const which = try r.tag(Tag);
                inline for (info.field_names, info.field_types) |name, Payload| {
                    if (which == @field(Tag, name)) return @unionInit(T, name, try r.value(Payload));
                }
                unreachable;
            },
            else => @compileError("no binary form for " ++ @typeName(T)),
        }
    }
};

/// The binary form of a module, as the shim writes it. The tests use it to prove the reader the inverse of the writer.
pub fn encode(gpa: Allocator, module: *const schema.Module) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, magic);
    try write(gpa, &out, schema.Module, module.*);
    return out.toOwnedSlice(gpa);
}

fn writeUnsigned(gpa: Allocator, out: *std.ArrayList(u8), v: anytype) Allocator.Error!void {
    var rest = v;
    while (true) {
        const b: u8 = @intCast(rest & leb_payload_mask);
        rest >>= leb_payload_bits;
        if (rest == 0) return out.append(gpa, b);
        try out.append(gpa, b | leb_continue);
    }
}

fn write(gpa: Allocator, out: *std.ArrayList(u8), comptime T: type, v: T) Allocator.Error!void {
    switch (@typeInfo(T)) {
        .void => {},
        .bool => try out.append(gpa, @intFromBool(v)),
        .int => |int| {
            if (T == u8) return out.append(gpa, v);
            if (int.signedness == .unsigned) return writeUnsigned(gpa, out, v);
            const U = std.meta.Int(.unsigned, @bitSizeOf(T));
            const sign_shift = @bitSizeOf(T) - 1;
            try writeUnsigned(gpa, out, @as(U, @bitCast((v << 1) ^ (v >> sign_shift))));
        },
        .float => {
            const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
            var buffer: [@sizeOf(Bits)]u8 = undefined;
            std.mem.writeInt(Bits, &buffer, @bitCast(v), .little);
            try out.appendSlice(gpa, &buffer);
        },
        .optional => |optional| if (v) |inner| {
            try out.append(gpa, option_some);
            try write(gpa, out, optional.child, inner);
        } else try out.append(gpa, option_none),
        .pointer => |pointer| {
            try writeUnsigned(gpa, out, v.len);
            if (pointer.child == u8) return out.appendSlice(gpa, v);
            for (v) |item| try write(gpa, out, pointer.child, item);
        },
        .array => |array| for (v) |item| try write(gpa, out, array.child, item),
        .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| try write(gpa, out, Field, @field(v, name)),
        .@"enum" => |info| {
            if (info.mode == .nonexhaustive) return writeUnsigned(gpa, out, @intFromEnum(v));
            const name = @tagName(v);
            try writeUnsigned(gpa, out, name.len);
            try out.appendSlice(gpa, name);
        },
        .@"union" => |info| {
            const name = @tagName(v);
            try writeUnsigned(gpa, out, name.len);
            try out.appendSlice(gpa, name);
            inline for (info.field_names, info.field_types) |field, Payload| {
                if (v == @field(info.tag_type.?, field)) return write(gpa, out, Payload, @field(v, field));
            }
        },
        else => @compileError("no binary form for " ++ @typeName(T)),
    }
}
