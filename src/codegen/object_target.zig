//! The object files zjit writes: ELF on Linux and Mach-O on Apple's systems, for x86-64 and AArch64.
const std = @import("std");
const object = @import("pyrlyn_jit").object;

const schema = @import("../zrmir.zig").schema;

/// Null when zjit does not generate code for the target. It follows the System V and AAPCS64 calling conventions,
/// as Linux and macOS do: not Windows'.
pub fn of(target: *const schema.Target) ?object.Target {
    if (target.pointer_width != 64 or target.endian != .little) return null;
    const triple = target.triple;
    const arch: object.Arch = if (std.mem.startsWith(u8, triple, "x86_64-"))
        .x86_64
    else if (std.mem.startsWith(u8, triple, "aarch64-") or std.mem.startsWith(u8, triple, "arm64-"))
        .aarch64
    else
        return null;
    const format: object.Format = if (target.is_like_darwin)
        .macho
    else if (std.mem.find(u8, triple, "-linux") != null)
        .elf
    else
        return null;
    return .{ .format = format, .arch = arch };
}
