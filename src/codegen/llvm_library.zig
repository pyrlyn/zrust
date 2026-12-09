//! The library that holds the LLVM half of the code generator, loaded the first time something needs LLVM and never
//! before: a unit that goes to LLVM, the object of the atomic helpers, the helpers of an earlier object, the version
//! `--version` prints, the keys of the object cache. `llvm_abi.zig` is the interface; this file is the program's side
//! of it.

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");

const abi = @import("llvm_abi.zig");
const backend_audit = @import("backend_audit.zig");
const atomics = @import("atomics.zig");
const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;

comptime {
    // Without the C library, `std.DynLib` on Linux maps the one file and nothing it depends on, and this one depends
    // on libLLVM.
    if (!builtin.link_libc) @compileError("the LLVM half is loaded by the C library's dlopen: link libc");
}

/// Where the library is installed, from the directory of `zrust-codegen`: next to the shim.
const install_dir = "../lib";

pub const Library = struct {
    api: abi.Api,
    /// The file it was loaded from.
    path: []const u8,
    /// Whether LLVM guards what its threads share. One built without threads does not, and compiles one module at a
    /// time.
    parallel: bool,
};

const State = enum(u8) { unloaded, loaded, unavailable };

var state: std.atomic.Value(State) = .init(.unloaded);
/// Held while the library is loaded, so that one thread does it and the others find it done.
var loading: std.Io.Mutex = .init;
/// Held by the one thread in a library whose LLVM is not `parallel`.
var serial: std.Io.Mutex = .init;
var library: Library = undefined;
/// Why there is no library, once `state` says so.
var unavailable: []const u8 = "";

/// What the library and the reason it is missing live in: both last as long as the process.
const forever = std.heap.page_allocator;

/// The library, loaded now if this is the first call. `whyUnavailable` says why there is none.
pub fn get(io: std.Io) error{Unavailable}!*const Library {
    switch (state.load(.acquire)) {
        .loaded => return &library,
        .unavailable => return error.Unavailable,
        .unloaded => {},
    }
    loading.lockUncancelable(io);
    defer loading.unlock(io);
    switch (state.load(.acquire)) {
        .loaded => return &library,
        .unavailable => return error.Unavailable,
        .unloaded => {},
    }
    var reason: []const u8 = "";
    if (load(io, &reason)) |loaded| {
        library = loaded;
        state.store(.loaded, .release);
        return &library;
    } else |err| {
        unavailable = switch (err) {
            error.OutOfMemory => "out of memory while loading the LLVM half of zrust-codegen",
            error.Unavailable => reason,
        };
        state.store(.unavailable, .release);
        return error.Unavailable;
    }
}

/// Why `get` failed, in words that name the file.
pub fn whyUnavailable() []const u8 {
    return unavailable;
}

fn load(io: std.Io, reason: *[]const u8) error{ OutOfMemory, Unavailable }!Library {
    backend_audit.current.record(.llvm_load);
    const program = std.process.executablePathAlloc(io, forever) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(reason, "cannot tell where zrust-codegen is, to find its LLVM half: {s}", .{@errorName(err)}),
    };
    const path = try std.fs.path.resolve(forever, &.{
        std.fs.path.dirname(program) orelse ".",
        install_dir,
        build_options.codegen_llvm_library,
    });
    var opened = std.DynLib.open(path) catch |err| {
        // The loader's own words say which file is missing, the library or one it needs in turn.
        const detail: []const u8 = if (std.c.dlerror()) |text| std.mem.span(text) else @errorName(err);
        return refuse(reason, "cannot load {s}, the LLVM half of zrust-codegen: {s}", .{ path, detail });
    };

    // Before anything else of it is touched: a library of another build may not even have the other functions.
    const identity_name = abi.Api.symbol_prefix ++ "identity";
    const identity = opened.lookup(@FieldType(abi.Api, "identity"), identity_name) orelse {
        return refuse(reason, "{s} is not the LLVM half of zrust-codegen: it has no `{s}`", .{ path, identity_name });
    };
    try sameBuild(reason, path, identity().slice());

    var api: abi.Api = undefined;
    const functions = @typeInfo(abi.Api).@"struct";
    inline for (functions.field_names, functions.field_types) |name, Function| {
        const symbol = abi.Api.symbol_prefix ++ name;
        @field(api, name) = opened.lookup(Function, symbol) orelse {
            return refuse(reason, "{s} is not the LLVM half of zrust-codegen: it has no `{s}`", .{ path, symbol });
        };
    }
    return .{ .api = api, .path = path, .parallel = api.start() };
}

/// Refuses a library that says it is anything but the one this program was built with.
fn sameBuild(reason: *[]const u8, path: []const u8, found: []const u8) error{ OutOfMemory, Unavailable }!void {
    if (std.mem.eql(u8, found, abi.identity)) return;
    return refuse(
        reason,
        "{s} is `{s}`, and this zrust-codegen needs `{s}`: they are not of one build, install both again",
        .{ path, found, abi.identity },
    );
}

fn refuse(reason: *[]const u8, comptime format: []const u8, args: anytype) error{ OutOfMemory, Unavailable } {
    reason.* = try std.fmt.allocPrint(forever, format, args);
    return error.Unavailable;
}

/// The library for a call that fails with a diagnostic.
fn need(io: std.Io, arena: std.mem.Allocator, diagnostic: *zrmir.Diagnostic) codegen.Error!*const Library {
    return get(io) catch codegen.fail(diagnostic, arena, "{s}", .{unavailable});
}

/// One thread at a time in a library whose LLVM is not `parallel`; nothing otherwise.
const Turn = struct {
    held: bool,

    fn take(io: std.Io, loaded: *const Library) Turn {
        if (!loaded.parallel) serial.lockUncancelable(io);
        return .{ .held = !loaded.parallel };
    }

    fn give(turn: Turn, io: std.Io) void {
        if (turn.held) serial.unlock(io);
    }
};

/// What the library answered, as an error of the code generator; its message is copied into `arena` and given back.
fn finish(
    loaded: *const Library,
    arena: std.mem.Allocator,
    status: abi.Status,
    message: *abi.Message,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!void {
    defer loaded.api.release(message);
    switch (status) {
        .ok => {},
        .out_of_memory => return error.OutOfMemory,
        .failed => {
            diagnostic.message = try arena.dupe(u8, message.slice());
            return error.CodegenFailed;
        },
    }
}

/// Compiles the module in `unit`, as it came, with LLVM into the file at `path`. `name` is what a crash names.
pub fn compile(
    arena: std.mem.Allocator,
    io: std.Io,
    name: []const u8,
    unit: []const u8,
    path: []const u8,
    options: codegen.Options,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!void {
    backend_audit.current.record(.llvm_compile);
    const loaded = try need(io, arena, diagnostic);
    const turn: Turn = .take(io, loaded);
    defer turn.give(io);
    var message: abi.Message = .{};
    const status = loaded.api.compile(&.{
        .name = .of(name),
        .unit = .of(unit),
        .out_path = .of(path),
        .output = @intFromEnum(options.output),
        .verify = options.verify,
        .verify_each = options.verify_each,
    }, &message);
    return finish(loaded, arena, status, &message, diagnostic);
}

/// Writes every helper the units of this process call to an object file at `path`. Only after every unit is done.
pub fn writeHelpers(
    arena: std.mem.Allocator,
    io: std.Io,
    registry: *const atomics.Registry,
    path: []const u8,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!void {
    backend_audit.current.record(.llvm_helpers);
    if (!registry.hasTarget()) return codegen.fail(diagnostic, arena, "atomic helpers without a target", .{});
    const loaded = try need(io, arena, diagnostic);
    const turn: Turn = .take(io, loaded);
    defer turn.give(io);
    const used = registry.snapshot();
    var message: abi.Message = .{};
    const status = loaded.api.write_helpers(&.{ .target = .of(&registry.target), .used = &used, .out_path = .of(path) }, &message);
    return finish(loaded, arena, status, &message, diagnostic);
}

/// Adds every helper the object file at `path` names, defines or calls to `registry`, and tells how many it names:
/// the helpers of an object that is not compiled now, taken from the object cache or an earlier build.
pub fn addHelpersOf(
    io: std.Io,
    registry: *atomics.Registry,
    path: []const u8,
) error{ OutOfMemory, Unreadable, Unavailable }!usize {
    backend_audit.current.record(.llvm_inspect);
    const loaded = try get(io);
    const turn: Turn = .take(io, loaded);
    defer turn.give(io);
    var used: atomics.Used = @splat(0);
    var count: usize = 0;
    switch (loaded.api.object_helpers(.of(path), &used, &count)) {
        .ok => {},
        .out_of_memory => return error.OutOfMemory,
        .failed => return error.Unreadable,
    }
    registry.merge(&used);
    return count;
}

/// The version of the LLVM that is loaded.
pub fn llvmVersion(io: std.Io) error{Unavailable}!abi.LlvmVersion {
    backend_audit.current.record(.llvm_version);
    const loaded = try get(io);
    var version: abi.LlvmVersion = .{};
    loaded.api.llvm_version(&version);
    return version;
}

test sameBuild {
    var reason: []const u8 = "";
    try sameBuild(&reason, "lib/libzrust_codegen_llvm.so", abi.identity);
    try std.testing.expectError(error.Unavailable, sameBuild(&reason, "lib/libzrust_codegen_llvm.so", "zrust-codegen-llvm 0"));
    defer forever.free(reason);
    try std.testing.expect(std.mem.startsWith(u8, reason, "lib/libzrust_codegen_llvm.so is `zrust-codegen-llvm 0`, and this zrust-codegen needs `zrust-codegen-llvm "));
}
