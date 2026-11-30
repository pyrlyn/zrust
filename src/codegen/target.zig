//! The LLVM target machine a ZRMIR module is compiled for.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");

pub fn createMachine(
    arena: std.mem.Allocator,
    source: *const zrmir.schema.Module,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!llvm.LLVMTargetMachineRef {
    return createMachineFor(arena, &source.target, source.opt_level, diagnostic);
}

/// The machine for `target` at `opt_level`, without the rest of a module.
pub fn createMachineFor(
    arena: std.mem.Allocator,
    target: *const zrmir.schema.Target,
    opt_level: zrmir.schema.OptLevel,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!llvm.LLVMTargetMachineRef {
    if (archOf(target.llvm_target) == null) {
        const name = archName(target.llvm_target);
        return codegen.fail(diagnostic, arena, "the architecture `{s}` is not supported yet", .{name});
    }

    const triple = try arena.dupeSentinel(u8, target.llvm_target, 0);
    var found: llvm.LLVMTargetRef = null;
    var message: [*c]u8 = null;
    if (llvm.LLVMGetTargetFromTriple(triple, &found, &message) != 0) {
        defer llvm.LLVMDisposeMessage(message);
        return codegen.fail(diagnostic, arena, "LLVM has no target for `{s}`: {s}", .{ triple, std.mem.span(message) });
    }

    // The same mapping rustc's own LLVM backend uses, so both compile a crate for the same machine.
    const level: llvm.LLVMCodeGenOptLevel = switch (opt_level) {
        .none => llvm.LLVMCodeGenLevelNone,
        .less => llvm.LLVMCodeGenLevelLess,
        .more, .size, .size_min => llvm.LLVMCodeGenLevelDefault,
        .aggressive => llvm.LLVMCodeGenLevelAggressive,
    };
    const reloc: llvm.LLVMRelocMode = switch (target.relocation_model) {
        .static => llvm.LLVMRelocStatic,
        // LLVM has no relocation model for a position-independent executable: it is PIC code linked differently.
        .pic, .pie => llvm.LLVMRelocPIC,
        .dynamic_no_pic => llvm.LLVMRelocDynamicNoPic,
        .ropi => llvm.LLVMRelocROPI,
        .rwpi => llvm.LLVMRelocRWPI,
        .ropi_rwpi => llvm.LLVMRelocROPI_RWPI,
    };
    return llvm.LLVMCreateTargetMachine(
        found,
        triple,
        try arena.dupeSentinel(u8, target.cpu, 0),
        try arena.dupeSentinel(u8, target.features, 0),
        level,
        reloc,
        llvm.LLVMCodeModelDefault,
    ) orelse codegen.fail(diagnostic, arena, "LLVM cannot make a target machine for `{s}`", .{triple});
}

/// The architectures code is generated for. One is listed here once its ABI lowering has been checked against
/// rustc's; LLVM itself is built with many more.
pub const Arch = enum { aarch64, x86_64 };

/// The architecture an LLVM target triple names, if it is one of ours.
pub fn archOf(llvm_target: []const u8) ?Arch {
    const name = archName(llvm_target);
    if (std.mem.eql(u8, name, "aarch64") or std.mem.eql(u8, name, "arm64")) return .aarch64;
    if (std.mem.eql(u8, name, "x86_64")) return .x86_64;
    return null;
}

fn archName(llvm_target: []const u8) []const u8 {
    return llvm_target[0 .. std.mem.findScalarPos(u8, llvm_target, 0, '-') orelse llvm_target.len];
}

/// Registers the LLVM backend of every architecture code is generated for. LLVM keeps its targets in one list for
/// the whole process and does not guard it, so this runs once, before the first module, and never from the threads
/// that compile them.
pub fn registerBackends() void {
    for (std.enums.values(Arch)) |arch| switch (arch) {
        .aarch64 => {
            llvm.LLVMInitializeAArch64TargetInfo();
            llvm.LLVMInitializeAArch64Target();
            llvm.LLVMInitializeAArch64TargetMC();
            llvm.LLVMInitializeAArch64AsmPrinter();
        },
        .x86_64 => {
            llvm.LLVMInitializeX86TargetInfo();
            llvm.LLVMInitializeX86Target();
            llvm.LLVMInitializeX86TargetMC();
            llvm.LLVMInitializeX86AsmPrinter();
        },
    };
}
