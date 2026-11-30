//! From a ZRMIR module to an object file, through LLVM or, for unoptimized objects, through zjit.

const std = @import("std");
const llvm = @import("llvm_c");

const emit = @import("codegen/emit.zig");
const target = @import("codegen/target.zig");
const zrmir = @import("zrmir.zig");
const zjit = @import("codegen/zjit.zig");

pub const lowerModule = @import("codegen/module.zig").lowerModule;
pub const registerBackends = target.registerBackends;

pub const Error = error{ CodegenFailed, OutOfMemory };

/// What `--emit` can ask for.
pub const Output = enum { obj, @"llvm-ir" };

/// How a module is compiled, beyond what the module itself says.
pub const Options = struct {
    output: Output = .obj,
    /// Whether LLVM checks the IR the lowering built before anything else reads it (`ZRUST_VERIFY_IR`).
    verify: bool = false,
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

/// What became of a module.
pub const Compiled = union(enum) {
    llvm,
    zjit,
    /// LLVM, after zjit refused the module.
    fallback: Fallback,
};

/// Why zjit refused a module that LLVM then compiled.
pub const Fallback = struct {
    /// The first refusal, with its place.
    reason: []const u8,
    /// Every refusal, when `Options.report` asks for them; empty otherwise.
    refusals: []const zjit.Refusal = &.{},
};

/// Compiles `source` into the file at `path`. Modules may be compiled from several threads at once, each with its own
/// arena, once `registerBackends` has run.
pub fn compile(
    arena: std.mem.Allocator,
    io: std.Io,
    source: *const zrmir.schema.Module,
    path: []const u8,
    options: Options,
    diagnostic: *zrmir.Diagnostic,
) Error!Compiled {
    const unoptimized_object = options.output == .obj and source.opt_level == .none;
    switch (options.backend) {
        .llvm => {},
        .zjit => {
            if (!unoptimized_object) return fail(diagnostic, arena, "zjit writes only unoptimized object files (opt-level 0, --emit=obj)", .{});
            try zjit.compile(arena, io, source, path, diagnostic, null);
            return .zjit;
        },
        .auto => if (unoptimized_object) {
            var refusals: std.ArrayList(zjit.Refusal) = .empty;
            if (zjit.compile(arena, io, source, path, diagnostic, if (options.report) &refusals else null)) |_| {
                return .zjit;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CodegenFailed => {
                    const reason = diagnostic.message;
                    diagnostic.* = .{};
                    try compileLlvm(arena, source, path, options, diagnostic);
                    return .{ .fallback = .{ .reason = reason, .refusals = refusals.items } };
                },
            }
        },
    }
    try compileLlvm(arena, source, path, options, diagnostic);
    return .llvm;
}

fn compileLlvm(
    arena: std.mem.Allocator,
    source: *const zrmir.schema.Module,
    path: []const u8,
    options: Options,
    diagnostic: *zrmir.Diagnostic,
) Error!void {
    const machine = try target.createMachine(arena, source, diagnostic);
    defer llvm.LLVMDisposeTargetMachine(machine);
    // Owns the module: disposing of the context disposes of everything built in it.
    const context = llvm.LLVMContextCreate();
    defer llvm.LLVMContextDispose(context);

    const module = try lowerModule(arena, source, context, machine, diagnostic);
    if (options.verify) try emit.verify(arena, module, diagnostic);
    try emit.optimize(arena, module, machine, source.opt_level, diagnostic);
    try emit.write(arena, module, machine, path, options.output, diagnostic);
}
