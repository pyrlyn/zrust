//! Reads and writes the binary form of ZRMIR (`docs/ZRMIR.md`, "Binary form"), which the shim hands `zrust-codegen`
//! in a build: the data model of `schema.zig`, its fields in order, without names. `shim/src/binary.rs` writes it.
//! The layout follows the Zig types alone, so the schema stays the one description of both forms:
//!
//! - `bool` and `u8`: one byte; a `[]const u8` is a length and the bytes.
//! - Other integers, the ids of `schema.Id` included: LEB128, signed ones zigzag-encoded. Floats: their bits.
//! - `?T`: a byte, 0 for null, 1 followed by the value. Slices: the length, then the elements. Structs: the fields.
//! - Enums and tagged unions: the number of the variant, then the payload of a union. A module numbers the variants of
//!   an enum from 0 in the order it first uses them, and that first use is followed by the names of the enum and of the
//!   variant. A name is therefore written once for a module, and neither side depends on the order in which the other
//!   declares its variants.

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

/// Walking the data model at compile time takes more branches than the compiler allows by default.
const collect_branch_quota = 200_000;

/// What the binary form numbers the variants of: every enum and tagged union `schema.Module` reaches, in the order a
/// walk of its fields meets them. An id (`schema.Id`) is not one: it is a number already.
const numbered: []const type = blk: {
    @setEvalBranchQuota(collect_branch_quota);
    var found: []const type = &.{};
    var visited: []const type = &.{};
    collect(schema.Module, &found, &visited);
    for (found, 0..) |T, place| {
        // The name of its enum is what tells a variant from another enum's.
        for (found[0..place]) |Earlier| {
            if (std.mem.eql(u8, baseName(Earlier), baseName(T))) @compileError("two enums named " ++ baseName(T));
        }
        // `Numbering` keeps a variant by its backing integer, which is its place in the declaration.
        for (@typeInfo(Tag(T)).@"enum".field_names, 0..) |name, variant| {
            if (@backingInt(@field(Tag(T), name)) == variant) continue;
            @compileError(baseName(T) ++ " sets the values of its variants");
        }
    }
    break :blk found;
};

fn collect(comptime T: type, comptime found: *[]const type, comptime visited: *[]const type) void {
    for (visited.*) |Visited| if (Visited == T) return;
    visited.* = visited.* ++ [_]type{T};
    switch (@typeInfo(T)) {
        .optional => |optional| collect(optional.child, found, visited),
        .pointer => |pointer| collect(pointer.child, found, visited),
        .array => |array| collect(array.child, found, visited),
        .@"struct" => |info| for (info.field_types) |Field| collect(Field, found, visited),
        .@"enum" => |info| if (info.mode != .nonexhaustive) {
            found.* = found.* ++ [_]type{T};
        },
        .@"union" => |info| {
            found.* = found.* ++ [_]type{T};
            for (info.field_types) |Payload| collect(Payload, found, visited);
        },
        else => {},
    }
}

/// The enum whose variants `T` has: `T` itself, or the tag of a union.
fn Tag(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .@"enum" => T,
        .@"union" => |info| info.tag_type orelse @compileError("an untagged union in ZRMIR: " ++ @typeName(T)),
        else => @compileError("no variants in " ++ @typeName(T)),
    };
}

/// The name `T` is declared under, which is the one `shim/src/zrmir.rs` declares it under too.
fn baseName(comptime T: type) []const u8 {
    const full = @typeName(T);
    const dot = std.mem.findScalarLast(u8, full, '.') orelse return full;
    return full[dot + 1 ..];
}

/// The place of `T` among the numbered enums.
fn placeOf(comptime T: type) comptime_int {
    for (numbered, 0..) |Numbered, place| if (Numbered == T) return place;
    @compileError(@typeName(T) ++ " is not part of a module");
}

/// Where the variants of `T` start in a table that has an entry for every variant of every numbered enum.
fn firstSlot(comptime T: type) comptime_int {
    var slot = 0;
    for (numbered[0..placeOf(T)]) |Earlier| slot += @typeInfo(Tag(Earlier)).@"enum".field_names.len;
    return slot;
}

const slot_count = blk: {
    var slots = 0;
    for (numbered) |T| slots += @typeInfo(Tag(T)).@"enum".field_names.len;
    break :blk slots;
};

/// A variant of a numbered enum or the number of one: there are far fewer of either than this holds.
const Slot = u16;

/// The numbers a module has given the variants it has used so far. The writer and the reader both keep one, and they
/// stay equal because a number is given at the same place of the module on both sides.
const Numbering = struct {
    /// By `placeOf` the enum: how many of its variants have a number, which is the number the next one takes.
    used: [numbered.len]Slot = @splat(0),
    /// By `firstSlot` of the enum plus the variant: its number, once it has one.
    number_of: [slot_count]?Slot = @splat(null),
    /// By `firstSlot` of the enum plus the number: the variant.
    variant_of: [slot_count]Slot = undefined,

    fn give(numbering: *Numbering, comptime T: type, variant: Slot) Slot {
        const first = comptime firstSlot(T);
        const used = &numbering.used[comptime placeOf(T)];
        const number = used.*;
        numbering.number_of[first + variant] = number;
        numbering.variant_of[first + number] = variant;
        used.* = number + 1;
        return number;
    }
};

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

/// The optimization level of a binary module, read from its first fields without decoding the rest: what tells which
/// code generator the module goes to. Null for whatever `decode` would refuse before it gets that far, and for a module
/// that is not binary.
pub fn optLevel(arena: Allocator, input: []const u8) ?schema.OptLevel {
    if (!isBinary(input)) return null;
    var reader: Reader = .{ .input = input, .at = magic.len, .arena = arena };
    const fields = @typeInfo(schema.Module).@"struct";
    const opt_level = comptime std.meta.fieldIndex(schema.Module, "opt_level").?;
    inline for (fields.field_types[0..opt_level]) |Field| _ = reader.value(Field) catch return null;
    return reader.value(fields.field_types[opt_level]) catch null;
}

const ReadError = error{
    OutOfMemory,
    Truncated,
    Overflow,
    UnknownTag,
    TagOutOfTurn,
    TagOfAnotherEnum,
    TagNamedTwice,
    BadBool,
    BadOption,
};

const Reader = struct {
    input: []const u8,
    at: usize,
    arena: Allocator,
    numbering: Numbering = .{},
    /// The name that was refused and the enum a variant was read for, for the message.
    unknown: []const u8 = "",
    expected: []const u8 = "",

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
            error.TagOutOfTurn => diagnostic.fail(
                r.arena,
                "byte {d}: a variant of `{s}` has a number the module has not given yet",
                .{ r.at, r.expected },
            ),
            error.TagOfAnotherEnum => diagnostic.fail(
                r.arena,
                "byte {d}: a variant of `{s}` where one of `{s}` belongs",
                .{ r.at, r.unknown, r.expected },
            ),
            error.TagNamedTwice => diagnostic.fail(
                r.arena,
                "byte {d}: the tag `{s}` of `{s}` is named twice",
                .{ r.at, r.unknown, r.expected },
            ),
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

    /// The variant of `T`, an enum or a tagged union, that comes next.
    fn tag(r: *Reader, comptime T: type) ReadError!Tag(T) {
        const first = comptime firstSlot(T);
        const number = try r.unsigned(Slot);
        const used = r.numbering.used[comptime placeOf(T)];
        if (number < used) return @fromBackingInt(@intCast(r.numbering.variant_of[first + number]));

        // The first use of a variant in the module, which names it.
        r.expected = comptime baseName(T);
        if (number > used) return error.TagOutOfTurn;
        r.unknown = try r.bytes();
        if (!std.mem.eql(u8, r.unknown, r.expected)) return error.TagOfAnotherEnum;
        r.unknown = try r.bytes();
        const named = std.meta.stringToEnum(Tag(T), r.unknown) orelse return error.UnknownTag;
        const variant: Slot = @backingInt(named);
        if (r.numbering.number_of[first + variant] != null) return error.TagNamedTwice;
        _ = r.numbering.give(T, variant);
        return named;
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
                if (info.mode == .nonexhaustive) return @fromBackingInt(@intCast(try r.unsigned(info.tag_type)));
                return r.tag(T);
            },
            .@"union" => |info| {
                const which = try r.tag(T);
                inline for (info.field_names, info.field_types) |name, Payload| {
                    if (which == @field(Tag(T), name)) return @unionInit(T, name, try r.value(Payload));
                }
                unreachable;
            },
            else => @compileError("no binary form for " ++ @typeName(T)),
        }
    }
};

/// The binary form of a module, as the shim writes it. The tests use it to prove the reader the inverse of the writer.
pub fn encode(gpa: Allocator, module: *const schema.Module) Allocator.Error![]u8 {
    var writer: Writer = .{ .gpa = gpa };
    errdefer writer.out.deinit(gpa);
    try writer.out.appendSlice(gpa, magic);
    try writer.value(schema.Module, module.*);
    return writer.out.toOwnedSlice(gpa);
}

const Writer = struct {
    gpa: Allocator,
    out: std.ArrayList(u8) = .empty,
    numbering: Numbering = .{},

    fn unsigned(w: *Writer, v: anytype) Allocator.Error!void {
        var rest = v;
        while (true) {
            const b: u8 = @intCast(rest & leb_payload_mask);
            rest >>= leb_payload_bits;
            if (rest == 0) return w.out.append(w.gpa, b);
            try w.out.append(w.gpa, b | leb_continue);
        }
    }

    fn bytes(w: *Writer, v: []const u8) Allocator.Error!void {
        try w.unsigned(v.len);
        try w.out.appendSlice(w.gpa, v);
    }

    /// The variant `v` of `T`, an enum or a tagged union: named where the module first uses it.
    fn tag(w: *Writer, comptime T: type, v: Tag(T)) Allocator.Error!void {
        const first = comptime firstSlot(T);
        const variant: Slot = @backingInt(v);
        if (w.numbering.number_of[first + variant]) |number| return w.unsigned(number);
        try w.unsigned(w.numbering.give(T, variant));
        try w.bytes(comptime baseName(T));
        try w.bytes(@tagName(v));
    }

    fn value(w: *Writer, comptime T: type, v: T) Allocator.Error!void {
        switch (@typeInfo(T)) {
            .void => {},
            .bool => try w.out.append(w.gpa, @intFromBool(v)),
            .int => |int| {
                if (T == u8) return w.out.append(w.gpa, v);
                if (int.signedness == .unsigned) return w.unsigned(v);
                const U = std.meta.Int(.unsigned, @bitSizeOf(T));
                const sign_shift = @bitSizeOf(T) - 1;
                try w.unsigned(@as(U, @bitCast((v << 1) ^ (v >> sign_shift))));
            },
            .float => {
                const Bits = std.meta.Int(.unsigned, @bitSizeOf(T));
                var buffer: [@sizeOf(Bits)]u8 = undefined;
                std.mem.writeInt(Bits, &buffer, @bitCast(v), .little);
                try w.out.appendSlice(w.gpa, &buffer);
            },
            .optional => |optional| if (v) |inner| {
                try w.out.append(w.gpa, option_some);
                try w.value(optional.child, inner);
            } else try w.out.append(w.gpa, option_none),
            .pointer => |pointer| {
                if (pointer.child == u8) return w.bytes(v);
                try w.unsigned(v.len);
                for (v) |item| try w.value(pointer.child, item);
            },
            .array => |array| for (v) |item| try w.value(array.child, item),
            .@"struct" => |info| inline for (info.field_names, info.field_types) |name, Field| {
                try w.value(Field, @field(v, name));
            },
            .@"enum" => |info| {
                if (info.mode == .nonexhaustive) return w.unsigned(@backingInt(v));
                try w.tag(T, v);
            },
            .@"union" => |info| {
                try w.tag(T, v);
                inline for (info.field_names, info.field_types) |field, Payload| {
                    if (v == @field(Tag(T), field)) return w.value(Payload, @field(v, field));
                }
            },
            else => @compileError("no binary form for " ++ @typeName(T)),
        }
    }
};

const testing = std.testing;

/// The message `input` is refused with when read as a sequence of `T`, or nothing when it is read.
fn readAll(arena: Allocator, comptime T: type, input: []const u8) ![]const u8 {
    var reader: Reader = .{ .input = input, .at = 0, .arena = arena };
    var diagnostic: Diagnostic = .{};
    const items = reader.value([]const T) catch |err| {
        reader.fail(err, &diagnostic) catch {};
        return diagnostic.message;
    };
    var writer: Writer = .{ .gpa = arena };
    try writer.value([]const T, items);
    // What was read is written back as it came: a module has one binary form.
    try testing.expectEqualSlices(u8, input, writer.out.items);
    return "";
}

test "a variant is named where a module first uses it, and is a number after that" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var writer: Writer = .{ .gpa = arena };
    try writer.value([]const schema.Endian, &.{ .big, .big, .little, .big, .little });
    // The numbers follow the order of use, not the order `Endian` declares its variants in.
    const endians = "\x05" ++ "\x00\x06Endian\x03big" ++ "\x00" ++ "\x01\x06Endian\x06little" ++ "\x00" ++ "\x01";
    try testing.expectEqualSlices(u8, endians, writer.out.items);
    try testing.expectEqualStrings("", try readAll(arena, schema.Endian, endians));

    // Every enum numbers its own variants: the first `PanicStrategy` is 0 again, and a union's payload follows its tag.
    try writer.value(schema.PanicStrategy, .abort);
    try writer.value(schema.Endian, .little);
    try writer.value(schema.StackProbes, .@"inline");
    try writer.value(schema.StackProbes, .@"inline");
    const rest = "\x00\x0dPanicStrategy\x05abort" ++ "\x01" ++ "\x00\x0bStackProbes\x06inline" ++ "\x00";
    try testing.expectEqualSlices(u8, endians ++ rest, writer.out.items);
}

test "a variant numbered or named wrongly is an error" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Endian = schema.Endian;

    try testing.expectEqualStrings(
        "byte 2: a variant of `Endian` has a number the module has not given yet",
        try readAll(arena, Endian, "\x01\x01"),
    );
    try testing.expectEqualStrings(
        "byte 14: a variant of `Endian` has a number the module has not given yet",
        try readAll(arena, Endian, "\x02" ++ "\x00\x06Endian\x03big" ++ "\x02"),
    );
    try testing.expectEqualStrings(
        "byte 10: a variant of `Linkage` where one of `Endian` belongs",
        try readAll(arena, Endian, "\x01" ++ "\x00\x07Linkage\x03big"),
    );
    try testing.expectEqualStrings(
        "byte 16: unknown tag `middle`",
        try readAll(arena, Endian, "\x01" ++ "\x00\x06Endian\x06middle"),
    );
    try testing.expectEqualStrings(
        "byte 25: the tag `big` of `Endian` is named twice",
        try readAll(arena, Endian, "\x02" ++ "\x00\x06Endian\x03big" ++ "\x01\x06Endian\x03big"),
    );
    try testing.expectEqualStrings(
        "byte 2: the module ends in the middle of a value",
        try readAll(arena, Endian, "\x01\x00"),
    );
}
