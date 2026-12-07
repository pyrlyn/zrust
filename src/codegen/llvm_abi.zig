//! The interface between `zrust-codegen` and the library that holds its LLVM half (`src/codegen_llvm.zig`), which
//! the program loads the first time something needs LLVM (`llvm_library.zig`): loading libLLVM costs every launch
//! about 16 ms of CPU, and most launches of a build compile nothing with it.
//!
//! The two are built together and are no use apart, but they are two files, so nothing but C types crosses between
//! them: a module goes over as the bytes it came in, and the library decodes it for itself.

const std = @import("std");
const build_options = @import("build_options");

const atomics = @import("atomics.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;

/// Changes whenever a function of `Api` changes what it takes, gives or means.
const interface_version = 2;

/// What the two halves compare before anything else is called: a library of another build may lay out a request
/// differently, read another ZRMIR or number the helpers otherwise.
pub const identity = std.fmt.comptimePrint(
    "zrust-codegen-llvm {d}, zrust {s}, ZRMIR {d}, {d} words of atomic helpers",
    .{ interface_version, build_options.version, schema.version, atomics.helper_words },
);

pub const Bytes = extern struct {
    ptr: [*]const u8,
    len: usize,

    pub fn of(bytes: []const u8) Bytes {
        return .{ .ptr = bytes.ptr, .len = bytes.len };
    }

    pub fn slice(bytes: Bytes) []const u8 {
        return bytes.ptr[0..bytes.len];
    }
};

/// What the library has to say about a failure, in memory of its own: `Api.release` gives it back.
pub const Message = extern struct {
    ptr: ?[*]u8 = null,
    len: usize = 0,

    pub fn slice(message: Message) []const u8 {
        return if (message.ptr) |ptr| ptr[0..message.len] else "";
    }
};

pub const Status = enum(c_int) {
    ok,
    /// The request cannot be met, and the message says why.
    failed,
    out_of_memory,
};

pub const LlvmVersion = extern struct { major: c_uint = 0, minor: c_uint = 0, patch: c_uint = 0 };

/// A module to compile with LLVM.
pub const Compile = extern struct {
    /// What a crash names: the `--in` name of the module.
    name: Bytes,
    /// The module as it came, binary or JSON.
    unit: Bytes,
    out_path: Bytes,
    /// A `codegen.Output`.
    output: c_uint,
    verify: bool,
    verify_each: bool = false,
};

/// `schema.Target`, field for field.
pub const Target = extern struct {
    triple: Bytes,
    llvm_target: Bytes,
    data_layout: Bytes,
    cpu: Bytes,
    features: Bytes,
    relocation_model: c_uint,
    tls_model: c_uint,
    pointer_width: u32,
    c_int_width: u32,
    endian: c_uint,
    is_like_darwin: bool,

    const fields = @typeInfo(schema.Target).@"struct";

    comptime {
        // A field `schema.Target` gains has to cross too: `of` refuses to compile without it here, and this refuses one
        // that is only here.
        std.debug.assert(fields.field_names.len == @typeInfo(Target).@"struct".field_names.len);
    }

    pub fn of(target: *const schema.Target) Target {
        var result: Target = undefined;
        inline for (fields.field_names, fields.field_types) |name, Field| {
            @field(result, name) = switch (@typeInfo(Field)) {
                .pointer => .of(@field(target, name)),
                .@"enum" => @intFromEnum(@field(target, name)),
                else => @field(target, name),
            };
        }
        return result;
    }

    /// Null when an enum holds a value `schema.Target` has no variant for. The strings are not copied.
    pub fn decoded(target: *const Target) ?schema.Target {
        var result: schema.Target = undefined;
        inline for (fields.field_names, fields.field_types) |name, Field| {
            @field(result, name) = switch (@typeInfo(Field)) {
                .pointer => @field(target, name).slice(),
                .@"enum" => std.enums.fromInt(Field, @field(target, name)) orelse return null,
                else => @field(target, name),
            };
        }
        return result;
    }
};

/// The object of the atomic helpers to write (`atomics.zig`).
pub const Helpers = extern struct {
    target: Target,
    used: *const atomics.Used,
    out_path: Bytes,
};

/// What the library exports, each under `symbol_prefix` and its name here. The library makes its exports from this
/// list and the program looks them up from it, so neither can have a function the other lacks.
pub const Api = struct {
    /// `identity` as the library was built with it. The one function that may be called before the identities are
    /// known to be equal.
    identity: *const fn () callconv(.c) Bytes,
    /// Registers LLVM's backends. Once, before any function below, and while no other thread is in the library: LLVM
    /// keeps its targets in one list for the whole process and does not guard it. Tells whether LLVM guards the rest
    /// of what its threads share; if it does not, the caller lets one thread into the library at a time.
    start: *const fn () callconv(.c) bool,
    /// The version of the LLVM that is loaded, not of the headers: this is the LLVM that generates the code.
    llvm_version: *const fn (version: *LlvmVersion) callconv(.c) void,
    compile: *const fn (request: *const Compile, message: *Message) callconv(.c) Status,
    write_helpers: *const fn (request: *const Helpers, message: *Message) callconv(.c) Status,
    /// Adds to `used` the helpers the object file at `path` names, and tells how many it names. A file that cannot be
    /// read as an object fails without a message.
    object_helpers: *const fn (path: Bytes, used: *atomics.Used, count: *usize) callconv(.c) Status,
    release: *const fn (message: *Message) callconv(.c) void,

    pub const symbol_prefix = "zrust_codegen_llvm_";
};

test Target {
    const target: schema.Target = .{
        .triple = "aarch64-apple-darwin",
        .llvm_target = "arm64-apple-macosx11.0.0",
        .data_layout = "e-m:o",
        .cpu = "apple-m1",
        .features = "",
        .relocation_model = .pic,
        .tls_model = .local_exec,
        .pointer_width = 64,
        .c_int_width = 32,
        .endian = .little,
        .is_like_darwin = true,
    };
    var crossed: Target = .of(&target);
    try std.testing.expectEqualDeep(target, crossed.decoded().?);
    crossed.tls_model = @typeInfo(schema.TlsModel).@"enum".field_names.len;
    try std.testing.expectEqual(null, crossed.decoded());
}
