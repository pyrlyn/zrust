//! ZRMIR, the format `zrust_shim` hands a codegen unit over in. `docs/ZRMIR.md` is the specification.

const std = @import("std");

pub const Diagnostic = @import("zrmir/Diagnostic.zig");
pub const codec = @import("zrmir/codec.zig");
pub const schema = @import("zrmir/schema.zig");
pub const validate = @import("zrmir/validate.zig").validate;

/// What compiling a module needs of its file: it decodes strictly and its references hold. `input` must outlive the
/// module.
pub fn load(arena: std.mem.Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    const module = try codec.decode(arena, input, diagnostic);
    try validate(arena, &module, diagnostic);
    return module;
}

/// Everything `zrust-codegen --check` promises about a file: what `load` does, and that the file is in canonical
/// form. Writing the module again to compare it costs a build time and proves nothing new about a file the shim wrote
/// a moment ago, so only a check does it; the tests check every file they dump. `input` must outlive the module.
pub fn check(arena: std.mem.Allocator, input: []const u8, diagnostic: *Diagnostic) Diagnostic.Error!schema.Module {
    const module = try load(arena, input, diagnostic);
    try codec.checkCanonical(arena, &module, input, diagnostic);
    return module;
}

test {
    _ = @import("zrmir/tests.zig");
}
