//! `zrust-jit`: runs a Rust program from its object files in memory instead of a linked executable (zrust's opt-in
//! JIT mode, docs/ZJIT.md "JIT mode"). It links the objects itself (`jit/link.zig`), with no LLVM.
//!
//! Under the name `zrust-jit-ld` it is the linker rustc is given (`-C linker=`): it links nothing, keeps the objects
//! rustc hands it (hard links next to the output, as rustc deletes its own), and writes in place of the executable a
//! launcher script and a manifest of what the program is made of. Run, the launcher starts `zrust-jit <manifest>`,
//! which loads the dynamic libraries, maps the objects and the archives' members it needs into memory, and calls
//! `main`.

const std = @import("std");
const builtin = @import("builtin");
const native = @import("jit/link.zig");
const stored = @import("jit/image.zig");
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
    extern "c" fn ferror(f: *FILE) c_int;
    extern "c" fn fread(buf: [*]u8, size: usize, count: usize, f: *FILE) usize;
    extern "c" fn fwrite(buf: [*]const u8, size: usize, count: usize, f: *FILE) usize;
    extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn link(from: [*:0]const u8, to: [*:0]const u8) c_int;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: c_uint) c_int;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
    extern "c" fn exit(status: c_int) noreturn;
    extern "c" var environ: [*:null]const ?[*:0]const u8;
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) isize;
    const O_RDONLY = 0;
    const SEEK_END = 2;
    const PROT_READ = 1;
    const MAP_PRIVATE = 2;
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
};

/// The name under which the program is the linker.
const linker_name = "zrust-jit-ld";
/// What the directory of the kept objects and the manifest is called, after the output's name.
const kept_suffix = ".jit";
/// The manifest's name inside that directory.
const manifest_name = "manifest";
/// The environment variable that names the manifest of the program running, for the runs of itself it starts.
const manifest_env = "ZRUST_JIT_MANIFEST";
/// The environment variable that has the runner show the program to debuggers even when none runs it.
const debug_env = "ZRUST_JIT_DEBUG";
/// The environment variable that says what to do with the program's stored image (`stored.Options`).
const image_env = "ZRUST_JIT_IMAGE";
/// How a launcher begins, which tells it from a manifest. It names the program to run, so it drops the manifest that a
/// program started by another one inherits: the runner would take the start for the other one running itself again.
pub const launcher_head =
    \\#!/bin/sh
    \\# Written by zrust-jit-ld: this program is not linked; zrust-jit loads its objects into memory and runs it.
++ "\nunset " ++ manifest_env;

const test_prefix = launcher_head ++ "\n" ++ @embedFile("jit/test_launcher.sh") ++ "run_test ";
const normal_prefix = launcher_head ++ "\nexec ";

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
    return run(arena, args[1], args[2..]);
}

/// A literal apostrophe closes the shell quotes, escapes the apostrophe and reopens the quotes.
const escaped_quote = "'\\''";

fn shellPath(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, arena, path, "'", escaped_quote);
}

/// Read one path in the exact format written by link, without invoking a shell.
fn takePath(rest: *[]const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rest.*, "'")) return null;
    const word = rest.*[1..];
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] != '\'') {
            i += 1;
        } else if (std.mem.startsWith(u8, word[i..], escaped_quote)) {
            i += escaped_quote.len;
        } else {
            rest.* = word[i + 1 ..];
            return word[0..i];
        }
    }
    return null;
}

fn manifestNamedBy(arena: std.mem.Allocator, text: []const u8) !?[]const u8 {
    const prefix = if (std.mem.startsWith(u8, text, test_prefix)) test_prefix else normal_prefix;
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    var rest = text[prefix.len..];
    _ = takePath(&rest) orelse return null;
    if (!std.mem.startsWith(u8, rest, " ")) return null;
    rest = rest[1..];
    const path = takePath(&rest) orelse return null;
    if (!std.mem.eql(u8, rest, " \"$@\"\n")) return null;
    return try std.mem.replaceOwned(u8, arena, path, escaped_quote, "'");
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

/// The program's own name: the launcher's, which the manifest's directory is named after (`<program>.jit/manifest`).
/// A manifest that is anywhere else names the program itself.
fn programName(manifest_path: []const u8) []const u8 {
    const dir = std.fs.path.dirname(manifest_path) orelse return manifest_path;
    if (dir.len <= kept_suffix.len or !std.mem.endsWith(u8, dir, kept_suffix)) return manifest_path;
    return dir[0 .. dir.len - kept_suffix.len];
}

test "a path that opens and cannot be read is an error, not an empty file" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InputOutput, readAll(arena.allocator(), "/"));
}

test "a program is named after the directory of its manifest, or after the manifest anywhere else" {
    try std.testing.expectEqualStrings("/t/debug/hello", programName("/t/debug/hello.jit/manifest"));
    try std.testing.expectEqualStrings("./manifest", programName("./manifest"));
    try std.testing.expectEqualStrings("manifest", programName("manifest"));
    try std.testing.expectEqualStrings("a/manifest", programName("a/manifest"));
}

/// The arguments, with each `@file` replaced by the arguments the file holds, one per line as rustc writes them: with a
/// backslash in front of every space and backslash.
fn expand(arena: std.mem.Allocator, args: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (args) |arg| {
        if (arg.len < 2 or arg[0] != '@') {
            try out.append(arena, arg);
            continue;
        }
        const text = try readAll(arena, arg[1..]);
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| try out.append(arena, try unescape(arena, line));
    }
    return out.items;
}

fn unescape(arena: std.mem.Allocator, line: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, line, '\\') == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) i += 1;
        try out.append(arena, line[i]);
    }
    return out.items;
}

test "an argument of a response file is what rustc escaped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "/t/a.o", "/t/a.o" },
        .{ "/My\\ Projects/a.o", "/My Projects/a.o" },
        .{ "a\\\\b", "a\\b" },
        .{ "a\\", "a\\" },
    }) |case| try std.testing.expectEqualStrings(case[1], try unescape(arena.allocator(), case[0]));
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
    // The end of the file and a failed read both give nothing more.
    if (c.ferror(f) != 0) return error.InputOutput;
    return out.items;
}

fn writeAll(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) !void {
    const f = c.fopen(try arena.dupeSentinel(u8, path, 0), "wb") orelse return error.AccessDenied;
    const written = c.fwrite(bytes.ptr, 1, bytes.len, f);
    // What is still buffered is written here: a full disk may show only now.
    if (c.fclose(f) != 0 or written != bytes.len) return error.NoSpaceLeft;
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

/// The name of a kept object. rustc puts a tag of its own run before `.rcgu.o` in an incremental build: without it the
/// same unit has the same name after an edit, and the stored image knows it again. The index tells names apart.
fn keptName(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const suffix = ".rcgu.o";
    const name = std.fs.path.basename(path);
    if (!std.mem.endsWith(u8, name, suffix)) return name;
    const stem = name[0 .. name.len - suffix.len];
    return std.mem.concat(arena, u8, &.{ stem[0 .. std.mem.lastIndexOfScalar(u8, stem, '.') orelse stem.len], suffix });
}

test "a kept object has one name in every run of rustc" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "/t/probe.0s9in71z8q3pg6j556zjmina5.1mpqv71.rcgu.o", "probe.0s9in71z8q3pg6j556zjmina5.rcgu.o" },
        .{ "/t/probe.0s9in71z8q3pg6j556zjmina5.0igzmjq.rcgu.o", "probe.0s9in71z8q3pg6j556zjmina5.rcgu.o" },
        .{ "/t/probe.rcgu.o", "probe.rcgu.o" },
        .{ "/t/native.v2.o", "native.v2.o" },
    }) |case| try std.testing.expectEqualStrings(case[1], try keptName(arena.allocator(), case[0]));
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

fn isStd(path: []const u8) bool {
    return std.mem.startsWith(u8, std.fs.path.basename(path), "libstd-") and std.mem.endsWith(u8, path, ".dylib");
}

fn link(arena: std.mem.Allocator, raw_args: []const []const u8) !u8 {
    const args = try expand(arena, raw_args);
    var compact = false;
    var output: ?[]const u8 = null;
    var dirs: std.ArrayList([]const u8) = .empty;
    var libraries: std.ArrayList([]const u8) = .empty;
    var frameworks: std.ArrayList([]const u8) = .empty;
    var inputs: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--zrust-compact-tests")) {
            compact = true;
        } else if (std.mem.eql(u8, arg, "-o") and i + 1 < args.len) {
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
    // A shell launcher loses DYLD_LIBRARY_PATH on macOS. Load the pinned
    // std before opening any library that imports it via @rpath.
    if (compact) {
        for (inputs.items) |input| {
            if (isStd(input)) try manifest.print(arena, "dylib {s}\n", .{try absolute(arena, input)});
        }
    }
    var own: usize = 0;
    for (inputs.items) |input| {
        if (compact and isStd(input)) continue;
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
                const kept = try std.fmt.allocPrint(arena, "{s}/{d}-{s}", .{ kept_dir, own, try keptName(arena, path) });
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
    const launcher = try std.fmt.allocPrint(arena, "{s}'{s}' '{s}' \"$@\"\n", .{ if (compact) test_prefix else normal_prefix, try shellPath(arena, runner), try shellPath(arena, try absolute(arena, manifest_path)) });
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

/// The runner links Mach-O arm64 objects (`jit/link.zig`).
const native_runner = builtin.cpu.arch == .aarch64 and builtin.os.tag.isDarwin();

fn run(arena: std.mem.Allocator, input_path: []const u8, program_args: []const []const u8) !u8 {
    if (!native_runner) return fail("the runner links Mach-O arm64 programs: it runs on macOS arm64 only", .{});
    // A launcher can be named "manifest" or sit next to objects from an older build. Follow its own path.
    const input = readAll(arena, input_path) catch return fail("cannot read the manifest or launcher '{s}'", .{input_path});
    const named = try manifestNamedBy(arena, input);
    const manifest_path = named orelse input_path;
    const manifest = if (named == null) input else readAll(arena, manifest_path) catch return fail("cannot read the manifest '{s}'", .{manifest_path});
    if (c.setenv(manifest_env, try arena.dupeSentinel(u8, manifest_path, 0), 1) != 0) return fail("cannot set {s}", .{manifest_env});

    // Load dynamic libraries concurrently with mapping and indexing objects/archives: `dlopen` is only needed once
    // `resolveDynamic` runs.
    var dylibs: std.ArrayList([:0]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "dylib ")) continue;
        try dylibs.append(arena, try arena.dupeSentinel(u8, line["dylib ".len..], 0));
    }
    const DylibLoad = struct {
        paths: []const [:0]const u8,
        thread: ?std.Thread = null,
        failed_path: ?[:0]const u8 = null,
        // `dlerror`'s text belongs to the thread that called `dlopen` and is freed when it exits: keep a copy.
        failed_err_buf: [1024]u8 = undefined,
        failed_err_len: usize = 0,

        fn run(state: *@This()) void {
            for (state.paths) |path| {
                if (c.dlopen(path, c.RTLD_NOW | c.RTLD_GLOBAL) == null) {
                    const text = std.mem.span(c.dlerror());
                    state.failed_err_len = @min(text.len, state.failed_err_buf.len);
                    @memcpy(state.failed_err_buf[0..state.failed_err_len], text[0..state.failed_err_len]);
                    state.failed_path = path;
                    return;
                }
            }
        }

        /// Whether every library is loaded, once the loading thread is done.
        pub fn wait(state: *@This()) bool {
            if (state.thread) |thread| thread.join();
            state.thread = null;
            return state.failed_path == null;
        }

        fn failedErr(state: *const @This()) []const u8 {
            return state.failed_err_buf[0..state.failed_err_len];
        }
    };
    var dylib_load: DylibLoad = .{ .paths = dylibs.items };
    if (dylibs.items.len > 0) {
        dylib_load.thread = std.Thread.spawn(.{}, DylibLoad.run, .{&dylib_load}) catch null;
        if (dylib_load.thread == null) dylib_load.run();
    }

    var inputs: std.ArrayList(native.Input) = .empty;
    lines.reset();
    while (lines.next()) |line| {
        const archive = std.mem.startsWith(u8, line, "archive ");
        if (!archive and !std.mem.startsWith(u8, line, "object ")) continue;
        const path = line[std.mem.indexOfScalar(u8, line, ' ').? + 1 ..];
        try inputs.append(arena, .{ .kind = if (archive) .archive else .object, .path = path });
    }

    // Debug info is copied and relocated only for a debugger: when one runs the program, or when asked (to attach one
    // later). It takes the objects, which a stored image leaves unread.
    const debugged = std.c.getenv(debug_env) != null or native.debuggerAttached();
    const options: stored.Options = if (std.c.getenv(image_env)) |text| .parse(std.mem.span(text)) else .{};
    var store: ?stored.Store = if (debugged or options.off) null else try .open(arena, options, manifest_path, manifest, try arena.dupeSentinel(u8, try selfPath(arena), 0), inputs.items);
    if (store) |*s| {
        if (try s.start(&dylib_load)) |ready| return start(arena, manifest_path, program_args, ready);
    }

    var linker: native.Linker = .{ .gpa = arena };
    const program = linkProgram(arena, &linker, inputs.items, &dylib_load, if (store) |*s| s.keep() else null) catch |err| {
        // A library that did not load is the first thing to fix, even when linking objects failed too.
        if (!dylib_load.wait()) {
            const path = dylib_load.failed_path.?;
            return fail("cannot load `{s}`: {s}", .{ path, dylib_load.failedErr() });
        }
        switch (err) {
            error.LinkFailed => {
                std.debug.print("zrust-jit: cannot link `{s}`:\n{s}", .{ manifest_path, linker.messages.items });
                return 1;
            },
            else => |e| return e,
        }
    };

    if (debugged) {
        linker.registerDebug(arena, program.layout) catch |err| switch (err) {
            error.LinkFailed => std.debug.print("zrust-jit: debuggers will not see the program:\n{s}", .{linker.messages.items}),
            else => |e| return e,
        };
    }
    if (store) |*s| s.save(&linker, program);
    return start(arena, manifest_path, program_args, .{ .main = program.main, .initializers = program.initializers });
}

/// Runs the program, whose end is the process's.
fn start(arena: std.mem.Allocator, manifest_path: []const u8, program_args: []const []const u8, program: stored.Start) !u8 {
    const name = programName(manifest_path);
    const argv = try arena.allocSentinel(?[*:0]const u8, program_args.len + 1, null);
    argv[0] = try arena.dupeSentinel(u8, name, 0);
    for (program_args, 1..) |arg, n| argv[n] = try arena.dupeSentinel(u8, arg, 0);
    // `std::env::args` does not read `main`'s arguments on Apple's systems but the C runtime's copy, which names the
    // runner and the manifest: it is pointed at the program's own.
    _NSGetArgc().* = @intCast(argv.len);
    _NSGetArgv().* = argv.ptr;
    for (program.initializers) |initializer| initializer(@intCast(argv.len), argv.ptr, c.environ);
    const status = program.main(@intCast(argv.len), argv.ptr);
    // As returning from a C `main` does: the status is the process's.
    c.exit(status);
}

fn linkProgram(arena: std.mem.Allocator, linker: *native.Linker, inputs: []const native.Input, dylibs: anytype, keeping: ?native.Keep) !native.Program {
    try linker.addInputs(inputs);
    try linker.resolveArchives(arena);
    if (!dylibs.wait()) return error.DylibFailed;
    try linker.resolveDynamic();
    return linker.finishKeeping(arena, keeping);
}
