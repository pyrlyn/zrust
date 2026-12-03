//! Stands in for the LLVM half of `zrust-codegen` (`src/codegen_llvm.zig`) in the tests of what loads it: a library
//! under its name that is not the one the program was built with. With `says_identity` it is the half of another
//! build; without, some other library altogether.

const options = @import("options");

/// What `src/codegen/llvm_abi.zig` passes a string as.
const Bytes = extern struct { ptr: [*]const u8, len: usize };

const identity = "zrust-codegen-llvm of another build";

fn sayIdentity() callconv(.c) Bytes {
    return .{ .ptr = identity.ptr, .len = identity.len };
}

/// Any library exports something.
fn nothing() callconv(.c) void {}

comptime {
    if (options.says_identity) {
        @export(&sayIdentity, .{ .name = "zrust_codegen_llvm_identity" });
    } else {
        @export(&nothing, .{ .name = "zrust_test_nothing" });
    }
}
