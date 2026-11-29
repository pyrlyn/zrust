//! Reads and writes ZRMIR modules as JSON.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Diagnostic = @import("Diagnostic.zig");
const schema = @import("schema.zig");

/// How much of the input an error message quotes on each side of the place it points at.
const excerpt_len = 48;

/// Strict: an unknown, missing or duplicate field or tag is an error. `input` must outlive the module, whose strings
/// point into it wherever they need no unescaping.
pub fn decode(arena: Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    // Read on its own first: a file of another version fails the full parse somewhere in the middle, with a message
    // about a field nobody recognises instead of the one thing that is actually wrong. A canonical file starts with
    // the header, which is then read in place; any other file is scanned for it.
    const header = canonicalHeader(input) orelse parse(Header, arena, input, .{ .ignore_unknown_fields = true }, diagnostic) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return diagnostic.fail(arena, "not a ZRMIR module: {s}", .{diagnostic.message}),
    };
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
    return parse(schema.Module, arena, input, .{}, diagnostic);
}

/// The fields that say what a file is. The canonical form writes them first, in this order.
pub const Header = struct { magic: []const u8, version: u32 };

/// How a canonical file starts: the magic, then the version.
const magic_prefix = "{\"magic\":\"";
const version_infix = "\",\"version\":";

/// The header of a file that starts the way a canonical one does, read without scanning the rest; null for any other
/// start, which `decode` leaves to the JSON parser. Only the start is looked at, so the file may still turn out to be
/// malformed or not canonical further on.
pub fn canonicalHeader(input: []const u8) ?Header {
    if (!std.mem.startsWith(u8, input, magic_prefix)) return null;
    const magic_end = std.mem.findAnyPos(u8, input, magic_prefix.len, "\"\\") orelse return null;
    // An escape in the magic would need unescaping: the parser does that.
    if (input[magic_end] != '"') return null;
    const rest = input[magic_end..];
    if (!std.mem.startsWith(u8, rest, version_infix)) return null;
    const digits_start = magic_end + version_infix.len;
    var digits_end = digits_start;
    while (digits_end < input.len and std.ascii.isDigit(input[digits_end])) digits_end += 1;
    // The version is followed by the next field or by the end of the object; a number with a sign, a fraction or an
    // exponent is not canonical, and the parser reports it.
    if (digits_end == digits_start or digits_end == input.len) return null;
    if (input[digits_end] != ',' and input[digits_end] != '}') return null;
    const version = std.fmt.parseInt(u32, input[digits_start..digits_end], 10) catch return null;
    return .{ .magic = input[magic_prefix.len..magic_end], .version = version };
}

fn parse(
    comptime T: type,
    arena: Allocator,
    input: []const u8,
    options: std.json.ParseOptions,
    diagnostic: *Diagnostic,
) Diagnostic.Error!T {
    var scanner: std.json.Scanner = .initCompleteInput(arena, input);
    var position: std.json.Diagnostics = .{};
    scanner.enableDiagnostics(&position);

    return std.json.parseFromTokenSourceLeaky(T, arena, &scanner, options) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const offset: usize = @intCast(position.getByteOffset());
        return diagnostic.fail(arena, "line {d}, column {d} (byte {d}): {s}, near `{s}`", .{
            position.getLine(),
            position.getColumn(),
            offset,
            describe(err),
            excerpt(input, offset),
        });
    };
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.UnknownField => "unknown field or tag",
        error.MissingField => "a required field is missing",
        error.DuplicateField => "duplicate field",
        error.UnexpectedToken => "a value of the wrong shape",
        error.InvalidEnumTag => "unknown enum value",
        error.Overflow => "number out of range",
        error.InvalidNumber, error.InvalidCharacter => "malformed number",
        error.SyntaxError => "malformed JSON",
        error.UnexpectedEndOfInput => "truncated JSON",
        else => @errorName(err),
    };
}

fn excerpt(input: []const u8, offset: usize) []const u8 {
    const at = @min(offset, input.len);
    return input[at -| excerpt_len..@min(input.len, at + excerpt_len)];
}

pub fn encode(arena: Allocator, module: *const schema.Module) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, module.*, .{});
}

/// A ZRMIR file is canonical: the encoder has one way to write a module, so writing the decoded module again must
/// give the input back byte for byte. That makes the decoder's leniencies (a number where a name belongs, a string
/// where a number belongs) errors too, and proves that the schema here loses nothing the file had.
pub fn checkCanonical(
    arena: Allocator,
    module: *const schema.Module,
    input: []const u8,
    diagnostic: *Diagnostic,
) Diagnostic.Error!void {
    const output = try encode(arena, module);
    const offset = std.mem.findDiff(u8, input, output) orelse return;
    return diagnostic.fail(
        arena,
        "byte {d}: the file is not canonical: it has `{s}` where writing the decoded module gives `{s}`",
        .{ offset, excerpt(input, offset), excerpt(output, offset) },
    );
}
