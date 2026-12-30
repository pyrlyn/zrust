//! Lightweight test root for the native atomic encoding matrix (no LLVM link or compiler build).
test {
    _ = @import("codegen/atomics_a64.zig");
    _ = @import("codegen/atomics_x64.zig");
    _ = @import("codegen/atomic_symbols.zig");
}
