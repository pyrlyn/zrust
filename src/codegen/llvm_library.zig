//! The library that holds the LLVM half of the code generator, loaded the first time something needs LLVM and never
//! before: a unit that goes to LLVM, the object of the atomic helpers, the helpers of an earlier object, the version
//! `--version` prints, the keys of the object cache. `llvm_abi.zig` is the interface; this file is the program's side
//! of it.

const builtin = @import("builtin");
const std = @import("std");
const build_options = @import("build_options");

const abi = @import("llvm_abi.zig");
const backend_audit = @import("backend_audit.zig");
const macho_dylib = @import("macho_dylib.zig");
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

// Set before any worker starts. Unit selection alone cannot prevent the helper
// writer and the object reader from loading LLVM independently.
var strict_debug = false;

pub fn disableForStrictDebug() void {
    strict_debug = true;
    unavailable = "strict debug requires native object inspection and code generation; LLVM is disabled";
    state.store(.unavailable, .release);
}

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
    const path = try libraryPath(forever, program);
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

/// Where the LLVM half of the executable at `program` is installed.
fn libraryPath(allocator: std.mem.Allocator, program: []const u8) error{OutOfMemory}![]u8 {
    return std.fs.path.resolve(allocator, &.{
        std.fs.path.dirname(program) orelse ".",
        install_dir,
        build_options.codegen_llvm_library,
    });
}

/// The files that decide what loading the LLVM half would map, found without loading it.
pub const Foreseen = struct {
    library: []const u8,
    /// Each file dyld would try for the libraries the LLVM half needs, in its order: those that are not there as
    /// well, since one that appears there later is what dyld would map instead.
    tried: []const []const u8,
    /// The file dyld would map for each of those libraries, which loading must confirm (`found` in the dyld images).
    found: []const []const u8,
};

/// What `get` would load, worked out the way dyld searches `@rpath`. Null where that cannot be told without loading:
/// outside macOS, an image that is not a thin 64-bit Mach-O, a library none of the run paths has, or a path token
/// this does not know. The `DYLD_` variables change the search too; the caller leaves them to loading.
pub fn foresee(arena: std.mem.Allocator, io: std.Io) error{OutOfMemory}!?Foreseen {
    if (comptime builtin.os.tag != .macos) return null;
    const program = std.process.executablePathAlloc(io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const path = try libraryPath(arena, program);
    const library_dir = std.fs.path.dirname(path) orelse return null;
    const program_dir = std.fs.path.dirname(program) orelse return null;
    const half = try commandsOf(arena, io, path) orelse return null;
    const executable = try commandsOf(arena, io, program) orelse return null;

    var tried: std.ArrayList([]const u8) = .empty;
    var found: std.ArrayList([]const u8) = .empty;
    for (half.libraries) |name| {
        if (std.mem.startsWith(u8, name, "@rpath/")) {
            const leaf = name["@rpath/".len..];
            // The run paths of the library first, then those of the executable that opens it.
            const searches = [_]struct { []const []const u8, []const u8 }{
                .{ half.rpaths, library_dir },
                .{ executable.rpaths, program_dir },
            };
            const hit = search: for (searches) |entry| {
                for (entry[0]) |rpath| {
                    const dir = try expand(arena, rpath, entry[1], program_dir) orelse return null;
                    const candidate = try std.fs.path.join(arena, &.{ dir, leaf });
                    try tried.append(arena, candidate);
                    if (exists(io, candidate)) break :search candidate;
                }
            } else return null;
            try found.append(arena, hit);
        } else if (name.len > 0 and name[0] == '@') {
            const resolved = try expand(arena, name, library_dir, program_dir) orelse return null;
            try tried.append(arena, resolved);
            if (exists(io, resolved)) try found.append(arena, resolved);
        } else if (!std.mem.startsWith(u8, name, "/usr/lib/") and !std.mem.startsWith(u8, name, "/System/")) {
            // The system's own libraries are part of the OS, not of the LLVM half; any other is its own.
            try tried.append(arena, name);
            if (exists(io, name)) try found.append(arena, name);
        }
    }
    return .{ .library = path, .tried = tried.items, .found = found.items };
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// `@loader_path` and `@executable_path` replaced; null for any other token, which dyld may know and this does not.
fn expand(arena: std.mem.Allocator, path: []const u8, loader_dir: []const u8, program_dir: []const u8) error{OutOfMemory}!?[]const u8 {
    if (path.len == 0 or path[0] != '@') return path;
    const tokens = [_]struct { []const u8, []const u8 }{ .{ "@loader_path", loader_dir }, .{ "@executable_path", program_dir } };
    for (tokens) |token| {
        if (!std.mem.startsWith(u8, path, token[0])) continue;
        const rest = path[token[0].len..];
        if (rest.len != 0 and rest[0] != '/') return null;
        return try std.mem.concat(arena, u8, &.{ token[1], rest });
    }
    return null;
}

/// The load commands of the image at `path`, read without the rest of it.
fn commandsOf(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!?macho_dylib.Commands {
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer file.close(io);
    var header: [@sizeOf(std.macho.mach_header_64)]u8 = undefined;
    if ((file.readPositionalAll(io, &header, 0) catch return null) != header.len) return null;
    const end = (macho_dylib.commandsEnd(&header) catch return null) orelse return null;
    if (end > 1 << 20) return null;
    const bytes = try arena.alloc(u8, end);
    if ((file.readPositionalAll(io, bytes, 0) catch return null) != end) return null;
    return macho_dylib.read(arena, bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Malformed => return null,
    };
}

test expand {
    const arena = std.testing.allocator;
    const loader = try expand(arena, "@loader_path/../lib", "/a/lib", "/a/bin");
    defer arena.free(loader.?);
    try std.testing.expectEqualStrings("/a/lib/../lib", loader.?);
    try std.testing.expectEqualStrings("/opt/llvm/lib", (try expand(arena, "/opt/llvm/lib", "/a/lib", "/a/bin")).?);
    try std.testing.expectEqual(null, try expand(arena, "@loader_pathx", "/a/lib", "/a/bin"));
    try std.testing.expectEqual(null, try expand(arena, "@rpath/x", "/a/lib", "/a/bin"));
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
    if (strict_debug) return codegen.fail(diagnostic, arena, "this atomic helper set is not supported by zjit in strict debug", .{});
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
    if (strict_debug) return error.Unavailable;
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
