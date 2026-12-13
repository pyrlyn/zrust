//! `zrust-jit`: runs a Rust program from its object files in memory, through LLVM's ORC JIT, instead of a linked
//! executable (zrust's opt-in JIT mode, docs/ZJIT.md "JIT mode").
//!
//! Under the name `zrust-jit-ld` it is the linker rustc is given (`-C linker=`): it links nothing, keeps the objects
//! rustc hands it (hard links next to the output, as rustc deletes its own), and writes in place of the executable a
//! launcher script and a manifest of what the program is made of. Run, the launcher starts `zrust-jit <manifest>`,
//! which loads the dynamic libraries, maps the objects and the archives' members it needs into memory, and calls
//! `main`.

const std = @import("std");
const builtin = @import("builtin");
const llvm = @import("llvm_c");
const jit_unwind = @import("jit_unwind.zig");
/// The C library functions the runner uses.
const c = struct {
    const FILE = opaque {};
    const RTLD_NOW = 0x2;
    const RTLD_GLOBAL = if (builtin.os.tag.isDarwin()) 0x8 else 0x100;
    const F_OK = 0;
    extern "c" fn dlopen(path: [*:0]const u8, mode: c_int) ?*anyopaque;
    extern "c" fn dlerror() [*:0]const u8;
    extern "c" fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*FILE;
    extern "c" fn fclose(f: *FILE) c_int;
    extern "c" fn fread(buf: [*]u8, size: usize, count: usize, f: *FILE) usize;
    extern "c" fn fwrite(buf: [*]const u8, size: usize, count: usize, f: *FILE) usize;
    extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn link(from: [*:0]const u8, to: [*:0]const u8) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
    extern "c" fn realloc(ptr: ?*anyopaque, size: usize) ?*anyopaque;
    extern "c" fn posix_memalign(memptr: *?*anyopaque, alignment: usize, size: usize) c_int;
    extern "c" fn exit(status: c_int) noreturn;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
    extern "c" fn malloc(size: usize) ?*anyopaque;
    /// `RTLD_DEFAULT`: every image the process has loaded.
    const RTLD_DEFAULT: ?*anyopaque = if (builtin.os.tag.isDarwin()) @ptrFromInt(@as(usize, @bitCast(@as(isize, -2)))) else null;
};

/// The name under which the program is the linker.
const linker_name = "zrust-jit-ld";
/// What the directory of the kept objects and the manifest is called, after the output's name.
const kept_suffix = ".jit";
/// The manifest's name inside that directory.
const manifest_name = "manifest";
/// The environment variable that names the manifest of the program running, for the runs of itself it starts.
const manifest_env = "ZRUST_JIT_MANIFEST";
/// The permissions of the launcher: an executable script.
const launcher_mode = 0o755;
/// Where Apple keeps the system frameworks that `-framework` names.
const frameworks_dir = "/System/Library/Frameworks";
/// Libraries the runner's process has already, or the system loads by name: `-l` of these needs nothing loaded.
const system_libraries = [_][]const u8{ "System", "c", "m", "pthread", "dl", "util", "resolv", "iconv", "rt", "gcc_s" };

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (std.mem.eql(u8, std.fs.path.basename(args[0]), linker_name)) return link(arena, args[1..]);
    // A program that runs itself again (`std::env::current_exe`) starts the runner, not its launcher, with its own
    // arguments: the runner left the manifest in the environment for it.
    if (std.c.getenv(manifest_env)) |inherited| {
        const path = std.mem.span(inherited);
        if (args.len < 2 or !std.mem.eql(u8, args[1], path)) return run(arena, path, args[1..]);
    }
    if (args.len < 2) {
        std.debug.print("usage: zrust-jit <manifest | launcher> [program arguments]\n       {s} <the linker arguments rustc passes>\n", .{linker_name});
        return 2;
    }
    return run(arena, try manifestOf(arena, args[1]), args[2..]);
}

/// The manifest a launcher stands for, so that a debugger, which cannot run the launcher's shell, can be pointed at
/// `zrust-jit <launcher>`; any other path is the manifest itself.
fn manifestOf(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const beside = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ path, kept_suffix, manifest_name });
    return if (c.access(try arena.dupeSentinel(u8, beside, 0), c.F_OK) == 0) beside else path;
}

// ---- The linker -------------------------------------------------------------------------------------------------

const Kind = enum { dylib, archive, object };

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("zrust-jit: " ++ format ++ "\n", args);
    return 1;
}

fn absolute(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const z = try arena.dupeSentinel(u8, path, 0);
    const resolved = c.realpath(z, null) orelse return error.FileNotFound;
    return arena.dupe(u8, std.mem.span(resolved));
}

/// The arguments, with each `@file` replaced by the arguments the file holds, one per line as rustc writes them.
fn expand(arena: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '@') {
            try out.append(arena, arg);
            continue;
        }
        const text = try readAll(arena, arg[1..]);
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| try out.append(arena, line);
    }
    return out.items;
}

fn readAll(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const f = c.fopen(try arena.dupeSentinel(u8, path, 0), "rb") orelse return error.FileNotFound;
    defer _ = c.fclose(f);
    var out: std.ArrayList(u8) = .empty;
    var buffer: [1 << 16]u8 = undefined;
    while (true) {
        const n = c.fread(&buffer, 1, buffer.len, f);
        if (n == 0) break;
        try out.appendSlice(arena, buffer[0..n]);
    }
    return out.items;
}

fn writeAll(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const f = c.fopen(try arena.dupeSentinel(u8, path, 0), "wb") orelse return error.AccessDenied;
    defer _ = c.fclose(f);
    if (c.fwrite(bytes.ptr, 1, bytes.len, f) != bytes.len) return error.NoSpaceLeft;
}

/// Keeps an object rustc will delete: a hard link costs no copy. Where one cannot be made, a copy.
fn keep(arena: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const to_z = try arena.dupeSentinel(u8, to, 0);
    // The object of an earlier link of the same output: replaced, as a linker replaces its output.
    _ = c.unlink(to_z);
    if (c.link(try arena.dupeSentinel(u8, from, 0), to_z) == 0) return;
    try writeAll(arena, to, try readAll(arena, from));
}

fn findLibrary(arena: std.mem.Allocator, dirs: []const []const u8, name: []const u8) !?[]const u8 {
    for (dirs) |dir| {
        for ([_][]const u8{ ".dylib", ".a" }) |ext| {
            const path = try std.fmt.allocPrint(arena, "{s}/lib{s}{s}", .{ dir, name, ext });
            if (c.access(try arena.dupeSentinel(u8, path, 0), c.F_OK) == 0) return try absolute(arena, path);
        }
    }
    return null;
}

/// Removes the objects an earlier link kept in the directory; the manifest is rewritten after.
fn removeObjects(arena: std.mem.Allocator, dir: []const u8) !void {
    const handle = std.c.opendir(try arena.dupeSentinel(u8, dir, 0)) orelse return error.FileNotFound;
    defer _ = std.c.closedir(handle);
    var stale: std.ArrayList([]const u8) = .empty;
    while (std.c.readdir(handle)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        if (std.mem.endsWith(u8, name, ".o")) try stale.append(arena, try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }));
    }
    for (stale.items) |path| _ = c.unlink(try arena.dupeSentinel(u8, path, 0));
}

/// The extensions of what rustc links: objects, archives (rlibs among them) and dynamic libraries.
const input_extensions = [_][]const u8{ ".o", ".rlib", ".a", ".dylib", ".so" };

fn isInput(arg: []const u8) bool {
    for (input_extensions) |ext| if (std.mem.endsWith(u8, arg, ext)) return true;
    return false;
}

fn link(arena: std.mem.Allocator, raw_args: []const []const u8) !u8 {
    const args = try expand(arena, raw_args);
    var output: ?[]const u8 = null;
    var dirs: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList([]const u8) = .empty;
    var frameworks: std.ArrayList([]const u8) = .empty;
    var inputs: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-o") and i + 1 < args.len) {
            i += 1;
            output = args[i];
        } else if (std.mem.eql(u8, arg, "-L") and i + 1 < args.len) {
            i += 1;
            try dirs.append(arena, args[i]);
        } else if (std.mem.startsWith(u8, arg, "-L")) {
            try dirs.append(arena, arg[2..]);
        } else if (std.mem.eql(u8, arg, "-framework") and i + 1 < args.len) {
            i += 1;
            try frameworks.append(arena, args[i]);
        } else if (std.mem.startsWith(u8, arg, "-l")) {
            try libraries.append(arena, arg[2..]);
        } else if (arg.len > 0 and arg[0] != '-' and isInput(arg)) {
            try inputs.append(arena, arg);
        }
        // Every other flag is about how a linker would lay out an executable, which no linker makes here, and so are
        // the values some take (`-platform_version macos 11.0.0 11.0.0`, `-syslibroot <dir>`): an input is told by
        // its extension.
    }
    const out = output orelse return fail("no output (`-o`) among the linker arguments", .{});
    const kept_dir = try std.fmt.allocPrint(arena, "{s}{s}", .{ out, kept_suffix });
    _ = c.mkdir(try arena.dupeSentinel(u8, kept_dir, 0), 0o755);

    // The objects of an earlier link of the same output: one with fewer codegen units would leave some behind.
    removeObjects(arena, kept_dir) catch return fail("cannot clear `{s}`", .{kept_dir});

    var manifest: std.ArrayList(u8) = .empty;
    var own: usize = 0;
    for (inputs.items) |input| {
        const kind: Kind = if (std.mem.endsWith(u8, input, ".dylib") or std.mem.endsWith(u8, input, ".so"))
            .dylib
        else if (std.mem.endsWith(u8, input, ".rlib") or std.mem.endsWith(u8, input, ".a"))
            .archive
        else
            .object;
        const path = absolute(arena, input) catch return fail("cannot find the input `{s}`", .{input});
        const recorded = switch (kind) {
            .dylib, .archive => path,
            // Kept one by one, not merged (`ld -r` would replace their DWARF with a debug map naming objects rustc
            // deletes). The index keeps apart two inputs of one name from different directories.
            .object => kept: {
                const kept = try std.fmt.allocPrint(arena, "{s}/{d}-{s}", .{ kept_dir, own, std.fs.path.basename(path) });
                own += 1;
                keep(arena, path, kept) catch return fail("cannot keep the object `{s}`", .{path});
                break :kept try absolute(arena, kept);
            },
        };
        try manifest.print(arena, "{s} {s}\n", .{ @tagName(kind), recorded });
    }
    libs: for (libraries.items) |name| {
        for (system_libraries) |system| if (std.mem.eql(u8, name, system)) continue :libs;
        const path = try findLibrary(arena, dirs.items, name) orelse
            return fail("cannot find the library `{s}` (`-l{s}`) in the `-L` directories", .{ name, name });
        const kind: Kind = if (std.mem.endsWith(u8, path, ".a")) .archive else .dylib;
        try manifest.print(arena, "{s} {s}\n", .{ @tagName(kind), path });
    }
    for (frameworks.items) |name| try manifest.print(arena, "dylib {s}/{s}.framework/{s}\n", .{ frameworks_dir, name, name });

    const manifest_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ kept_dir, manifest_name });
    try writeAll(arena, manifest_path, manifest.items);
    const self = try absolute(arena, try selfPath(arena));
    const runner = try std.fmt.allocPrint(arena, "{s}/zrust-jit", .{std.fs.path.dirname(self) orelse "."});
    const launcher = try std.fmt.allocPrint(arena,
        \\#!/bin/sh
        \\# Written by zrust-jit-ld: this program is not linked; zrust-jit loads its objects into memory and runs it.
        \\exec '{s}' '{s}' "$@"
        \\
    , .{ runner, try absolute(arena, manifest_path) });
    const out_z = try arena.dupeSentinel(u8, out, 0);
    _ = c.unlink(out_z);
    try writeAll(arena, out, launcher);
    if (c.chmod(out_z, launcher_mode) != 0) return fail("cannot make `{s}` executable", .{out});
    return 0;
}

/// The longest path of this program the runner takes.
const max_path = 4096;

fn selfPath(arena: std.mem.Allocator) ![]const u8 {
    var buffer: [max_path]u8 = @splat(0);
    if (builtin.os.tag.isDarwin()) {
        var size: u32 = buffer.len;
        if (_NSGetExecutablePath(&buffer, &size) != 0) return error.NameTooLong;
    } else {
        if (c.readlink("/proc/self/exe", &buffer, buffer.len - 1) < 0) return error.FileNotFound;
    }
    return arena.dupe(u8, std.mem.sliceTo(&buffer, 0));
}

extern fn _NSGetExecutablePath(buf: [*]u8, size: *u32) c_int;
extern fn _NSGetArgc() *c_int;
extern fn _NSGetArgv() *[*:null]const ?[*:0]const u8;

// ---- The runner -------------------------------------------------------------------------------------------------

fn check(err: llvm.LLVMErrorRef, what: []const u8) bool {
    if (err == null) return true;
    const message = llvm.LLVMGetErrorMessage(err);
    defer llvm.LLVMDisposeErrorMessage(message);
    std.debug.print("zrust-jit: {s}: {s}\n", .{ what, message });
    return false;
}

fn run(arena: std.mem.Allocator, manifest_path: []const u8, program_args: []const []const u8) !u8 {
    const manifest = readAll(arena, manifest_path) catch return fail("cannot read the manifest `{s}`", .{manifest_path});
    if (c.setenv(manifest_env, try arena.dupeSentinel(u8, manifest_path, 0), 1) != 0) return fail("cannot set {s}", .{manifest_env});
    switch (builtin.cpu.arch) {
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
        else => @compileError("zrust-jit runs on AArch64 and x86-64 only"),
    }

    // The dynamic libraries first, globally: the JIT finds what the objects call in them through the process.
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "dylib ")) continue;
        const path = line["dylib ".len..];
        if (c.dlopen(try arena.dupeSentinel(u8, path, 0), c.RTLD_NOW | c.RTLD_GLOBAL) == null) {
            return fail("cannot load `{s}`: {s}", .{ path, std.mem.span(c.dlerror()) });
        }
    }

    var jit: llvm.LLVMOrcLLJITRef = undefined;
    if (!check(llvm.LLVMOrcCreateLLJIT(&jit, llvm.LLVMOrcCreateLLJITBuilder()), "creating the JIT")) return 1;
    // Each object is registered through the GDB JIT interface (`__jit_debug_register_code`), which LLDB reads once
    // told to (`plugin.jit-loader.gdb.enable on`): source breakpoints and symbolicated backtraces in JIT-ed code.
    if (!check(llvm.LLVMOrcLLJITEnableDebugSupport(jit), "registering with debuggers")) return 1;
    const main_dylib = llvm.LLVMOrcLLJITGetMainJITDylib(jit);
    var process: llvm.LLVMOrcDefinitionGeneratorRef = undefined;
    if (!check(llvm.LLVMOrcCreateDynamicLibrarySearchGeneratorForProcess(&process, llvm.LLVMOrcLLJITGetGlobalPrefix(jit), null, null), "searching the process")) return 1;
    llvm.LLVMOrcJITDylibAddGenerator(main_dylib, process);

    // The runtime of emulated thread-local storage, which the objects of JIT mode reach their thread-locals by.
    var runtime = [_]llvm.LLVMOrcCSymbolMapPair{.{
        .Name = llvm.LLVMOrcLLJITMangleAndIntern(jit, "__emutls_get_address"),
        .Sym = .{
            .Address = @intFromPtr(&emutlsGetAddress),
            .Flags = .{ .GenericFlags = llvm.LLVMJITSymbolGenericFlagsExported | llvm.LLVMJITSymbolGenericFlagsCallable, .TargetFlags = 0 },
        },
    }};
    if (!check(llvm.LLVMOrcJITDylibDefine(main_dylib, llvm.LLVMOrcAbsoluteSymbols(&runtime, runtime.len)), "defining the runtime")) return 1;

    // A thread-local static of the standard library that the program's code names (a generic of `std` instantiated in
    // it) is a native one, in `libstd`'s dylib: its emulated control variable is made here, pointing at it.
    if (builtin.os.tag.isDarwin()) {
        llvm.LLVMOrcJITDylibAddGenerator(main_dylib, llvm.LLVMOrcCreateCustomCAPIDefinitionGenerator(nativeThreadLocals, null, null));
    }

    // Every object, the archives' members included, goes through `keepUnwindTail` before JITLink links it. The
    // transform layer is an object layer, and the C API's handles of both are the C++ objects' addresses, which single
    // inheritance makes the same: the archives' generator can be given it.
    const transform = llvm.LLVMOrcLLJITGetObjTransformLayer(jit);
    llvm.LLVMOrcObjectTransformLayerSetTransform(transform, keepUnwindTail, null);
    const layer: llvm.LLVMOrcObjectLayerRef = @ptrCast(transform);
    lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "archive ")) {
            const path = try arena.dupeSentinel(u8, line["archive ".len..], 0);
            var generator: llvm.LLVMOrcDefinitionGeneratorRef = undefined;
            if (!check(llvm.LLVMOrcCreateStaticLibrarySearchGeneratorForPath(&generator, layer, path), path)) return 1;
            llvm.LLVMOrcJITDylibAddGenerator(main_dylib, generator);
        } else if (std.mem.startsWith(u8, line, "object ")) {
            const path = try arena.dupeSentinel(u8, line["object ".len..], 0);
            var buffer: llvm.LLVMMemoryBufferRef = undefined;
            var message: [*c]u8 = null;
            if (llvm.LLVMCreateMemoryBufferWithContentsOfFile(path, &buffer, &message) != 0) {
                return fail("cannot read `{s}`: {s}", .{ path, std.mem.span(message) });
            }
            if (!check(llvm.LLVMOrcLLJITAddObjectFile(jit, main_dylib, buffer), path)) return 1;
        }
    }

    var address: llvm.LLVMOrcExecutorAddress = 0;
    if (!check(llvm.LLVMOrcLLJITLookup(jit, &address, "main"), "finding `main`")) return 1;
    const entry: *const fn (c_int, [*:null]const ?[*:0]const u8) callconv(.c) c_int = @ptrFromInt(address);

    // The program's own name is the launcher's, which the manifest's directory is named after.
    const program = std.fs.path.dirname(manifest_path) orelse manifest_path;
    const name = program[0 .. program.len - kept_suffix.len];
    const argv = try arena.allocSentinel(?[*:0]const u8, program_args.len + 1, null);
    argv[0] = try arena.dupeSentinel(u8, name, 0);
    for (program_args, 1..) |arg, n| argv[n] = try arena.dupeSentinel(u8, arg, 0);
    // `std::env::args` does not read `main`'s arguments on Apple's systems but the C runtime's copy, which names the
    // runner and the manifest: it is pointed at the program's own.
    if (builtin.os.tag.isDarwin()) {
        _NSGetArgc().* = @intCast(argv.len);
        _NSGetArgv().* = argv.ptr;
    }
    const status = entry(@intCast(argv.len), argv.ptr);
    // As returning from a C `main` does: the status is the process's.
    c.exit(status);
}

/// Copies an object whose last function's unwind info JITLink would lose (`jit_unwind`) and changes what keeps it in
/// the copy. An object it cannot read is linked as it is: JITLink judges it.
fn keepUnwindTail(_: ?*anyopaque, object: [*c]llvm.LLVMMemoryBufferRef) callconv(.c) llvm.LLVMErrorRef {
    const buffer = object.*;
    const start = llvm.LLVMGetBufferStart(buffer);
    const size = llvm.LLVMGetBufferSize(buffer);
    const tail = (jit_unwind.tail(@as([*]const u8, @ptrCast(start))[0..size]) catch null) orelse return null;
    const copy = llvm.LLVMCreateMemoryBufferWithMemoryRangeCopy(start, size, "zrust-jit object");
    // The copy is LLVM's own allocation, writable, though the C API hands out its contents as `const`.
    const bytes: [*]u8 = @ptrCast(@constCast(llvm.LLVMGetBufferStart(copy)));
    if (tail.desc) |offset| {
        const desc = bytes[offset..][0..2];
        std.mem.writeInt(u16, desc, std.mem.readInt(u16, desc, .little) | std.macho.N_NO_DEAD_STRIP, .little);
    }
    if (tail.encoding) |offset| {
        const encoding = bytes[offset..][0..4];
        std.mem.writeInt(u32, encoding, std.mem.readInt(u32, encoding, .little) | jit_unwind.unmergeable_bit, .little);
    }
    llvm.LLVMDisposeMemoryBuffer(buffer);
    object.* = copy;
    return null;
}

// ---- Emulated thread-local storage ------------------------------------------------------------------------------

/// What LLVM's emulation of a thread-local variable makes of it: `__emutls_v.<name>`.
const Control = extern struct {
    size: usize,
    alignment: usize,
    /// 0 until a thread first asks for the variable; then its slot in every thread's table, from 1.
    index: usize,
    /// The initial bytes, or null for zeroes.
    template: ?[*]const u8,
};

/// The `size` of a control variable made for a native thread-local variable of a dynamic library, whose `template` is
/// then the variable's descriptor (Apple's `__thread_vars` entry): no emulated variable is that large.
const native_marker = std.math.maxInt(usize);

/// The descriptor of a native thread-local variable on Apple's systems: `thunk(descriptor)` is its address in the
/// calling thread.
const TlvDescriptor = extern struct {
    thunk: *const fn (*TlvDescriptor) callconv(.c) *anyopaque,
    key: usize,
    offset: usize,
};

/// The symbol prefix of an emulated control variable, as the objects name it (with the platform's `_`).
const mangled_control_prefix = if (builtin.os.tag.isDarwin()) "___emutls_v." else "__emutls_v.";

fn nativeThreadLocals(
    _: llvm.LLVMOrcDefinitionGeneratorRef,
    _: ?*anyopaque,
    _: [*c]llvm.LLVMOrcLookupStateRef,
    _: llvm.LLVMOrcLookupKind,
    dylib: llvm.LLVMOrcJITDylibRef,
    _: llvm.LLVMOrcJITDylibLookupFlags,
    set: llvm.LLVMOrcCLookupSet,
    count: usize,
) callconv(.c) llvm.LLVMErrorRef {
    for (set[0..count]) |element| {
        const name = std.mem.span(llvm.LLVMOrcSymbolStringPoolEntryStr(element.Name));
        if (!std.mem.startsWith(u8, name, mangled_control_prefix)) continue;
        // `dlsym` takes the name without the platform's `_`, which the variable's name after the prefix lacks too.
        const native = name[mangled_control_prefix.len..];
        var buffer: [max_path]u8 = undefined;
        if (native.len >= buffer.len) continue;
        @memcpy(buffer[0..native.len], native);
        buffer[native.len] = 0;
        const descriptor = c.dlsym(c.RTLD_DEFAULT, buffer[0..native.len :0]) orelse continue;
        const control: *Control = @ptrCast(@alignCast(c.malloc(@sizeOf(Control)) orelse return null));
        control.* = .{ .size = native_marker, .alignment = 0, .index = 0, .template = @ptrCast(descriptor) };
        llvm.LLVMOrcRetainSymbolStringPoolEntry(element.Name);
        var pair = [_]llvm.LLVMOrcCSymbolMapPair{.{
            .Name = element.Name,
            .Sym = .{ .Address = @intFromPtr(control), .Flags = .{ .GenericFlags = llvm.LLVMJITSymbolGenericFlagsExported, .TargetFlags = 0 } },
        }};
        if (llvm.LLVMOrcJITDylibDefine(dylib, llvm.LLVMOrcAbsoluteSymbols(&pair, pair.len))) |err| return err;
    }
    return null;
}

/// The last slot given to a variable.
var last_index: std.atomic.Value(usize) = .init(0);
/// This thread's copies, by slot (slot `n` at `n - 1`).
threadlocal var copies: []?*anyopaque = &.{};

/// A thread's copy of a variable is allocated the first time the thread asks for it, from its template, and lives as
/// long as the process: a thread's copies are not freed when it ends, as the variables' own destructors run at the
/// end of a thread in an order nothing here controls.
fn emutlsGetAddress(control: *Control) callconv(.c) *anyopaque {
    if (control.size == native_marker) {
        const descriptor: *TlvDescriptor = @ptrCast(@alignCast(@constCast(control.template.?)));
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
    if (control.template) |template| @memcpy(bytes[0..control.size], template[0..control.size]) else @memset(bytes[0..control.size], 0);
    copies[index - 1] = memory;
    return memory.?;
}
