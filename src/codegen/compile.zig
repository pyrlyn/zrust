//! Which code generator a decoded module goes to, and zjit's turn at it. LLVM's turn is `llvm_library.compile`, which
//! takes the module as bytes: the caller frees this module first, so that LLVM does not start on top of it.

const std = @import("std");

const codegen = @import("../codegen.zig");
const zjit = @import("zjit.zig");
const zrmir = @import("../zrmir.zig");

/// What zjit made of a module.
pub const Attempt = union(enum) {
    /// The object file is written.
    compiled,
    /// The module is not zjit's to compile: LLVM was asked for, or the module is not an unoptimized object.
    left,
    /// zjit refused the module, and LLVM compiles it instead.
    refused: Refusal,
};

/// Why zjit refused a module that LLVM then compiles.
pub const Refusal = struct {
    /// The first refusal, with its place.
    reason: []const u8,
    /// Every refusal, when `Options.report` asks for them; empty otherwise.
    refusals: []const zjit.Refusal = &.{},
};

/// Gives `source` to zjit if it is zjit's to compile, which then writes the file at `path`. Under
/// `ZRUST_BACKEND=zjit` what zjit cannot compile is the error; otherwise it is left to LLVM. Modules may be compiled
/// from several threads at once, each with its own arena.
pub fn withZjit(
    arena: std.mem.Allocator,
    io: std.Io,
    source: *const zrmir.schema.Module,
    path: []const u8,
    options: codegen.Options,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!Attempt {
    const unoptimized_object = options.output == .obj and source.opt_level == .none;
    switch (options.backend) {
        .llvm => return .left,
        .zjit => {
            if (!unoptimized_object) return codegen.fail(diagnostic, arena, "zjit writes only unoptimized object files (opt-level 0, --emit=obj)", .{});
            try zjit.compile(arena, io, source, path, diagnostic, null);
            return .compiled;
        },
        .auto => {
            if (!unoptimized_object) return .left;
            var refusals: std.ArrayList(zjit.Refusal) = .empty;
            if (zjit.compile(arena, io, source, path, diagnostic, if (options.report) &refusals else null)) |_| {
                return .compiled;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.CodegenFailed => {
                    const reason = diagnostic.message;
                    diagnostic.* = .{};
                    return .{ .refused = .{ .reason = reason, .refusals = refusals.items } };
                },
            }
        },
    }
}
