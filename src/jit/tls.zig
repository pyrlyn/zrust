//! Thread-local storage of the programs the native runner links (docs/ZJIT.md "JIT mode").
//!
//! Native Mach-O thread-locals: each variable has a descriptor in `__thread_vars` (`thunk`, `key`, `offset`), and
//! code reaches the variable by calling `thunk(descriptor)`. dyld cannot serve the image's descriptors (it knows
//! only the images it loaded), so the runner points every descriptor of its image at `thunk` here, with one pthread
//! key for the image: each thread's block is a copy of the image's template (`__thread_data`, then the zeroes of
//! `__thread_bss`), made on the thread's first access and freed when the thread ends.
//!
//! Emulated thread-locals (`-Z tls-model=emulated`, LLVM's `__emutls_get_address`) are served too, for objects built
//! that way.

const std = @import("std");
const builtin = @import("builtin");

const c = struct {
    const pthread_key_t = c_ulong;
    extern "c" fn pthread_key_create(key: *pthread_key_t, destructor: ?*const fn (?*anyopaque) callconv(.c) void) c_int;
    extern "c" fn pthread_getspecific(key: pthread_key_t) ?*anyopaque;
    extern "c" fn pthread_setspecific(key: pthread_key_t, value: ?*const anyopaque) c_int;
    extern "c" fn posix_memalign(memptr: *?*anyopaque, alignment: usize, size: usize) c_int;
    extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
    extern "c" fn free(ptr: ?*anyopaque) void;
    extern "c" fn _tlv_atexit(termfunc: *const fn (?*anyopaque) callconv(.c) void, objaddr: ?*anyopaque) void;
};

/// A native thread-local variable's descriptor (Apple's `__thread_vars` entry): `thunk(descriptor)` is the
/// variable's address in the calling thread.
pub const Descriptor = extern struct {
    thunk: *const fn (*Descriptor) callconv(.c) *anyopaque,
    key: usize,
    offset: usize,
};

/// The image's thread-local template: one image per process.
var template: []const u8 = &.{};
var block_size: usize = 0;
var block_alignment: usize = 16;
var image_key: c.pthread_key_t = 0;

/// Sets up the image's thread-locals and returns the key its descriptors take. `data` is the initial bytes
/// (`__thread_data`); the block is `size` bytes, the rest zero (`__thread_bss`).
pub fn setup(data: []const u8, size: usize, alignment: usize) !usize {
    if (data.len > size) return error.BadTemplate;
    template = data;
    block_size = @max(size, 1);
    block_alignment = @max(alignment, 16);
    if (c.pthread_key_create(&image_key, release) != 0) return error.NoKey;
    return image_key;
}

/// What a descriptor's `thunk` is: `tlv_get_addr`'s contract, as code calling it assumes. `x0` is the descriptor
/// and the result; everything else but `x16`, `x17`, the link register and the flags is preserved, the full
/// 128 bits of every vector register included. The fast path reads the thread's slot of the key directly, as
/// `pthread_getspecific` does on Apple's arm64 systems.
pub const thunk = if (native) thunkArm64 else thunkElsewhere;

/// Native thread-locals of Mach-O arm64 objects are what the runner serves.
pub const native = builtin.cpu.arch == .aarch64 and builtin.os.tag.isDarwin();

fn thunkElsewhere(_: *Descriptor) callconv(.c) *anyopaque {
    @panic("zrust-jit: native thread-locals are served on macOS arm64 only");
}

fn thunkArm64() callconv(.naked) noreturn {
    asm volatile (
        \\ ldr x16, [x0, #8]
        \\ mrs x17, tpidrro_el0
        \\ and x17, x17, #0xfffffffffffffff8
        \\ ldr x17, [x17, x16, lsl #3]
        \\ cbz x17, 1f
        \\ ldr x16, [x0, #16]
        \\ add x0, x17, x16
        \\ ret
        \\1:
        \\ stp x29, x30, [sp, #-16]!
        \\ mov x29, sp
        \\ sub sp, sp, #640
        \\ stp x1, x2, [sp, #0]
        \\ stp x3, x4, [sp, #16]
        \\ stp x5, x6, [sp, #32]
        \\ stp x7, x8, [sp, #48]
        \\ stp x9, x10, [sp, #64]
        \\ stp x11, x12, [sp, #80]
        \\ stp x13, x14, [sp, #96]
        \\ str x15, [sp, #112]
        \\ stp q0, q1, [sp, #128]
        \\ stp q2, q3, [sp, #160]
        \\ stp q4, q5, [sp, #192]
        \\ stp q6, q7, [sp, #224]
        \\ stp q8, q9, [sp, #256]
        \\ stp q10, q11, [sp, #288]
        \\ stp q12, q13, [sp, #320]
        \\ stp q14, q15, [sp, #352]
        \\ stp q16, q17, [sp, #384]
        \\ stp q18, q19, [sp, #416]
        \\ stp q20, q21, [sp, #448]
        \\ stp q22, q23, [sp, #480]
        \\ stp q24, q25, [sp, #512]
        \\ stp q26, q27, [sp, #544]
        \\ stp q28, q29, [sp, #576]
        \\ stp q30, q31, [sp, #608]
        \\ bl _zrust_jit_tlv_allocate
        \\ ldp x1, x2, [sp, #0]
        \\ ldp x3, x4, [sp, #16]
        \\ ldp x5, x6, [sp, #32]
        \\ ldp x7, x8, [sp, #48]
        \\ ldp x9, x10, [sp, #64]
        \\ ldp x11, x12, [sp, #80]
        \\ ldp x13, x14, [sp, #96]
        \\ ldr x15, [sp, #112]
        \\ ldp q0, q1, [sp, #128]
        \\ ldp q2, q3, [sp, #160]
        \\ ldp q4, q5, [sp, #192]
        \\ ldp q6, q7, [sp, #224]
        \\ ldp q8, q9, [sp, #256]
        \\ ldp q10, q11, [sp, #288]
        \\ ldp q12, q13, [sp, #320]
        \\ ldp q14, q15, [sp, #352]
        \\ ldp q16, q17, [sp, #384]
        \\ ldp q18, q19, [sp, #416]
        \\ ldp q20, q21, [sp, #448]
        \\ ldp q22, q23, [sp, #480]
        \\ ldp q24, q25, [sp, #512]
        \\ ldp q26, q27, [sp, #544]
        \\ ldp q28, q29, [sp, #576]
        \\ ldp q30, q31, [sp, #608]
        \\ mov sp, x29
        \\ ldp x29, x30, [sp], #16
        \\ ret
    );
}

/// The slow path of `thunk`: the calling thread's first access to the image's thread-locals.
export fn zrust_jit_tlv_allocate(descriptor: *Descriptor) callconv(.c) *anyopaque {
    const key: c.pthread_key_t = descriptor.key;
    const block: [*]u8 = if (c.pthread_getspecific(key)) |existing| @ptrCast(existing) else fresh: {
        var memory: ?*anyopaque = null;
        if (c.posix_memalign(&memory, block_alignment, block_size) != 0) @panic("zrust-jit: out of memory for thread-locals");
        const bytes: [*]u8 = @ptrCast(memory.?);
        @memcpy(bytes[0..template.len], template);
        @memset(bytes[template.len..block_size], 0);
        if (c.pthread_setspecific(key, bytes) != 0) @panic("zrust-jit: cannot set a thread's thread-locals");
        break :fresh bytes;
    };
    return block + descriptor.offset;
}

/// The key's destructor. pthread runs the destructors of the keys a program creates in the order they were created,
/// and dyld created the key of the thread's terminators (`_tlv_atexit`, which run the program's thread-local
/// destructors) before the program started: the block outlives them. pthread clears the slot first, so a destructor
/// that runs later and touches a thread-local gets a fresh block, freed in pthread's next round.
fn release(block: ?*anyopaque) callconv(.c) void {
    c.free(block);
}

// ---- Emulated thread-local storage ------------------------------------------------------------------------------

/// What LLVM's emulation of a thread-local variable makes of it: `__emutls_v.<name>`.
pub const Control = extern struct {
    size: usize,
    alignment: usize,
    /// 0 until a thread first asks for the variable; then its slot in every thread's table, from 1.
    index: usize,
    /// The initial bytes, or null for zeroes.
    template: ?[*]const u8,
};

/// The `size` of a control variable made for a native thread-local variable of a dynamic library, whose `template`
/// is then the variable's descriptor: no emulated variable is that large.
const native_marker = std.math.maxInt(usize);

/// A control variable for a native thread-local of a dynamic library, which code built with emulated thread-locals
/// names by its emulated name.
pub fn nativeControl(descriptor: *const Descriptor) !*Control {
    var memory: ?*anyopaque = null;
    if (c.posix_memalign(&memory, @alignOf(Control), @sizeOf(Control)) != 0) return error.OutOfMemory;
    const control: *Control = @ptrCast(@alignCast(memory.?));
    control.* = .{ .size = native_marker, .alignment = 0, .index = 0, .template = @ptrCast(descriptor) };
    return control;
}

/// The last slot given to a variable.
var last_index: std.atomic.Value(usize) = .init(0);
/// This thread's copies, by slot (slot `n` at `n - 1`).
threadlocal var copies: []?*anyopaque = &.{};

/// A thread's copy of a variable is allocated the first time the thread asks for it, from its template, and lives as
/// long as the process: a thread's copies are not freed when it ends, as the variables' own destructors run at the
/// end of a thread in an order nothing here controls.
pub fn emutlsGetAddress(control: *Control) callconv(.c) *anyopaque {
    if (control.size == native_marker) {
        const descriptor: *Descriptor = @ptrCast(@alignCast(@constCast(control.template.?)));
        return descriptor.thunk(descriptor);
    }
    var index = @atomicLoad(usize, &control.index, .acquire);
    if (index == 0) {
        const fresh = last_index.fetchAdd(1, .monotonic) + 1;
        index = if (@cmpxchgStrong(usize, &control.index, 0, fresh, .acq_rel, .acquire)) |won| won else fresh;
    }
    if (index > copies.len) {
        const grown_len = @max(index, copies.len * 2);
        const raw = c.realloc(if (copies.len == 0) null else @ptrCast(copies.ptr), grown_len * @sizeOf(?*anyopaque)) orelse @panic("out of memory");
        const grown: [*]?*anyopaque = @ptrCast(@alignCast(raw));
        @memset(grown[copies.len..grown_len], null);
        copies = grown[0..grown_len];
    }
    if (copies[index - 1]) |copy| return copy;
    var memory: ?*anyopaque = null;
    if (c.posix_memalign(&memory, @max(control.alignment, @sizeOf(usize)), @max(control.size, 1)) != 0) @panic("out of memory");
    const bytes: [*]u8 = @ptrCast(memory.?);
    if (control.template) |bytes_of| @memcpy(bytes[0..control.size], bytes_of[0..control.size]) else @memset(bytes[0..control.size], 0);
    copies[index - 1] = memory;
    return memory.?;
}

// ---- Tests ----------------------------------------------------------------------------------------------------------

/// What a thread saw: its variable's first value, the address, and the value a destructor registered after the first
/// access read at thread exit.
const Seen = struct { first: u64 = 0, address: usize = 0, at_exit: u64 = 0 };

var descriptors: [2]Descriptor = undefined;

fn onExit(seen: ?*anyopaque) callconv(.c) void {
    const out: *Seen = @ptrCast(@alignCast(seen.?));
    const variable: *u64 = @ptrCast(@alignCast(descriptors[0].thunk(&descriptors[0])));
    out.at_exit = variable.*;
}

fn worker(seen: *Seen, value: u64) void {
    // Registered before the thread's first access, as `std` registers its destructors' runner when a thread starts.
    if (value % 2 == 0) c._tlv_atexit(onExit, seen);
    const variable: *u64 = @ptrCast(@alignCast(descriptors[0].thunk(&descriptors[0])));
    seen.first = variable.*;
    seen.address = @intFromPtr(variable);
    variable.* = value;
    // Or after it.
    if (value % 2 == 1) c._tlv_atexit(onExit, seen);
    const zeroed: *u64 = @ptrCast(@alignCast(descriptors[1].thunk(&descriptors[1])));
    std.debug.assert(zeroed.* == 0);
}

test "native thread-locals: per-thread copies of the template, alive for destructors at thread exit" {
    if (!native) return error.SkipZigTest;
    const data = std.mem.toBytes(@as(u64, 7));
    const key = try setup(&data, 16, 8);
    descriptors[0] = .{ .thunk = @ptrCast(&thunk), .key = key, .offset = 0 };
    descriptors[1] = .{ .thunk = @ptrCast(&thunk), .key = key, .offset = 8 };
    var seen: [4]Seen = @splat(.{});
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, worker, .{ &seen[i], 100 + i });
    for (threads) |thread| thread.join();
    for (seen, 0..) |s, i| {
        try std.testing.expectEqual(@as(u64, 7), s.first);
        try std.testing.expectEqual(@as(u64, 100 + i), s.at_exit);
    }
    // The main thread has a copy of its own, and the fast path finds it again.
    const main_copy: *u64 = @ptrCast(@alignCast(descriptors[0].thunk(&descriptors[0])));
    try std.testing.expectEqual(@as(u64, 7), main_copy.*);
    main_copy.* = 8;
    try std.testing.expectEqual(main_copy, @as(*u64, @ptrCast(@alignCast(descriptors[0].thunk(&descriptors[0])))));
    try std.testing.expectEqual(@as(u64, 8), main_copy.*);
}

test "native thread-locals: the thunk keeps vector and argument registers" {
    if (!native) return error.SkipZigTest;
    const key = try setup(&.{}, 8, 8);
    descriptors[0] = .{ .thunk = @ptrCast(&thunk), .key = key, .offset = 0 };
    var thread_result: u64 = 0;
    const check = struct {
        fn run(out: *u64) void {
            // On a new thread: the slow path.
            out.* = callKeeping(&descriptors[0]);
        }
    };
    const thread = try std.Thread.spawn(.{}, check.run, .{&thread_result});
    thread.join();
    try std.testing.expectEqual(@as(u64, 0), thread_result);
    // Again on this thread, the slow path then the fast path.
    try std.testing.expectEqual(@as(u64, 0), callKeeping(&descriptors[0]));
    try std.testing.expectEqual(@as(u64, 0), callKeeping(&descriptors[0]));
}

/// Calls the thunk with known values in `x1`..`x15` and `v0`..`v31` and returns how many came back changed.
fn callKeeping(descriptor: *Descriptor) u64 {
    return asm volatile (
        \\ stp x19, x20, [sp, #-16]!
        \\ stp x29, x30, [sp, #-16]!
        \\ mov x19, x0
        \\ mov x1, #1
        \\ mov x2, #2
        \\ mov x3, #3
        \\ mov x4, #4
        \\ mov x5, #5
        \\ mov x6, #6
        \\ mov x7, #7
        \\ mov x8, #8
        \\ mov x9, #9
        \\ mov x10, #10
        \\ mov x11, #11
        \\ mov x12, #12
        \\ mov x13, #13
        \\ mov x14, #14
        \\ mov x15, #15
        \\ movi v0.16b, #0x10
        \\ movi v7.16b, #0x17
        \\ movi v8.16b, #0x18
        \\ movi v15.16b, #0x1f
        \\ movi v16.16b, #0x20
        \\ movi v31.16b, #0x3f
        \\ blr x17
        \\ mov x20, #0
        \\ cmp x1, #1
        \\ cinc x20, x20, ne
        \\ cmp x8, #8
        \\ cinc x20, x20, ne
        \\ cmp x15, #15
        \\ cinc x20, x20, ne
        \\ mov x1, v0.d[1]
        \\ mov x2, #0x1010101010101010
        \\ cmp x1, x2
        \\ cinc x20, x20, ne
        \\ mov x1, v8.d[1]
        \\ mov x2, #0x1818181818181818
        \\ cmp x1, x2
        \\ cinc x20, x20, ne
        \\ mov x1, v31.d[1]
        \\ mov x2, #0x3f3f3f3f3f3f3f3f
        \\ cmp x1, x2
        \\ cinc x20, x20, ne
        \\ mov x0, x20
        \\ ldp x29, x30, [sp], #16
        \\ ldp x19, x20, [sp], #16
        : [ret] "={x0}" (-> u64),
        : [d] "{x0}" (descriptor),
          [target] "{x17}" (descriptor.thunk),
        : .{ .x1 = true, .x2 = true, .x3 = true, .x4 = true, .x5 = true, .x6 = true, .x7 = true, .x8 = true, .x9 = true, .x10 = true, .x11 = true, .x12 = true, .x13 = true, .x14 = true, .x15 = true, .x16 = true, .x17 = true, .v0 = true, .v7 = true, .v8 = true, .v15 = true, .v16 = true, .v31 = true, .memory = true });
}
