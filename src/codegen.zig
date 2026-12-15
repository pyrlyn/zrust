//! What the two halves of the code generator share: `zrust-codegen` itself, which compiles unoptimized objects with
//! zjit, and the library with LLVM that it loads when something needs LLVM (`codegen/llvm_library.zig`).

const std = @import("std");

const zrmir = @import("zrmir.zig");

pub const Error = error{ CodegenFailed, OutOfMemory };

/// What `--emit` can ask for.
pub const Output = enum { obj, @"llvm-ir" };

/// How a module is compiled, beyond what the module itself says.
pub const Options = struct {
    output: Output = .obj,
    /// Whether LLVM checks the IR the lowering built before anything else reads it (`ZRUST_VERIFY_IR`).
    verify: bool = false,
    /// Whether LLVM also checks the IR after every pass of the pipeline (`ZRUST_VERIFY_IR=each`): a pass that breaks
    /// the IR is then named, rather than whatever reads the broken IR later.
    verify_each: bool = false,
    /// Which code generator compiles it (`ZRUST_BACKEND`).
    backend: Backend = .auto,
    /// Whether a module zjit refuses has every refusal listed, rather than the first (`ZRUST_ZJIT_VERBOSE=2`).
    report: bool = false,
};

/// Records why a module cannot be compiled, in the diagnostic the caller prints.
pub fn fail(
    diagnostic: *zrmir.Diagnostic,
    arena: std.mem.Allocator,
    comptime format: []const u8,
    args: anytype,
) Error {
    diagnostic.message = try std.fmt.allocPrint(arena, format, args);
    return error.CodegenFailed;
}

/// Which code generator compiles a module, as `ZRUST_BACKEND` asks.
pub const Backend = enum {
    /// zjit for an unoptimized object, LLVM for the rest and for every module zjit refuses.
    auto,
    llvm,
    /// zjit alone: a module it refuses is an error.
    zjit,
};

/// The module this thread is compiling, for a panic to name: a crash takes every module of the process with it, and
/// its stack trace does not say which one was at fault. Each half has its own, since each has its own panic handler.
pub threadlocal var compiling: ?[]const u8 = null;

/// The panic handler of both halves.
pub fn panicNamingModule(message: []const u8, first_trace_addr: ?usize) noreturn {
    if (compiling) |path| std.debug.print("zrust-codegen: {s}: the code generator crashed\n", .{path});
    std.debug.defaultPanic(message, first_trace_addr);
}
