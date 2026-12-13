//! The two symbols of the GDB JIT interface (`jit/debug.zig`), in an object of their own built without debug info.
//! With debug info the executable's debug map would hold a `N_GSYM` stab of `__jit_debug_descriptor` at address 0,
//! which LLDB sometimes takes for the descriptor, and then it never sees the program. `debug.zig` writes the same
//! layout of the two structures.

const Entry = extern struct {
    next_entry: ?*Entry,
    prev_entry: ?*Entry,
    symfile_addr: [*]const u8,
    symfile_size: u64,
};

const Descriptor = extern struct {
    version: u32,
    action_flag: u32,
    relevant_entry: ?*Entry,
    first_entry: ?*Entry,
};

export var __jit_debug_descriptor: Descriptor = .{ .version = 1, .action_flag = 0, .relevant_entry = null, .first_entry = null };

/// The debugger stops here to read the descriptor.
export fn __jit_debug_register_code() callconv(.c) void {
    asm volatile ("" ::: .{ .memory = true });
}
