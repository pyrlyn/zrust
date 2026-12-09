//! Test root for the ZJIT object-writer integration, separately from the full compiler build.
test {
    _ = @import("codegen/atomics_native.zig");
    _ = @import("codegen/native_barrier.zig");
    _ = @import("codegen/macho_retention_object_test.zig");
}
