//! Shows the native runner's code to debuggers (docs/ZJIT.md "JIT mode") through the GDB JIT interface, which LLDB
//! reads when told to (`settings set plugin.jit-loader.gdb.enable on`).
//!
//! For each object the runner registers an in-memory Mach-O object: its sections at their run addresses (headers
//! only: the debugger reads the code from the process), its defined symbols at their run addresses, and its
//! `__DWARF` sections with their relocations applied, so every address in them is a run address. LLDB takes a
//! section address of such an object as its load address.

const std = @import("std");
const macho = std.macho;
const reader = @import("macho.zig");

/// The GDB JIT interface: the debugger puts a breakpoint on `__jit_debug_register_code` and reads
/// `__jit_debug_descriptor` when it is hit. Both are defined in `gdb_jit.zig`, which this module does not import (it
/// would define them a second time), so the layout of the two structures is written in both.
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
extern var __jit_debug_descriptor: Descriptor;
extern fn __jit_debug_register_code() callconv(.c) void;

const jit_register_fn = 1;

/// Hands a debug object to the debugger. `bytes` must live as long as the process.
pub fn register(gpa: std.mem.Allocator, bytes: []const u8) !void {
    const entry = try gpa.create(Entry);
    entry.* = .{ .next_entry = __jit_debug_descriptor.first_entry, .prev_entry = null, .symfile_addr = bytes.ptr, .symfile_size = bytes.len };
    if (entry.next_entry) |next| next.prev_entry = entry;
    __jit_debug_descriptor.first_entry = entry;
    __jit_debug_descriptor.relevant_entry = entry;
    __jit_debug_descriptor.action_flag = jit_register_fn;
    __jit_debug_register_code();
}

extern "c" fn sysctl(name: [*]const c_int, namelen: c_uint, oldp: ?*anyopaque, oldlenp: ?*usize, newp: ?*anyopaque, newlen: usize) c_int;
extern "c" fn getpid() c_int;

/// Whether a debugger traces the process (Apple's `P_TRACED`, as Technical Q&A QA1361 reads it).
pub fn traced() bool {
    // `struct kinfo_proc` is 648 bytes on 64-bit macOS; `kp_proc.p_flag` is at offset 32.
    var info: [648]u8 align(8) = @splat(0);
    var size: usize = info.len;
    const CTL_KERN = 1;
    const KERN_PROC = 14;
    const KERN_PROC_PID = 1;
    const P_TRACED = 0x0000_0800;
    const mib = [_]c_int{ CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid() };
    if (sysctl(&mib, mib.len, &info, &size, null, 0) != 0 or size < 36) return false;
    return std.mem.readInt(i32, info[32..36], .little) & P_TRACED != 0;
}

/// A loaded section of the object, at its run address, or one of its `__DWARF` sections with relocated contents.
pub const Section = struct {
    header: macho.section_64,
    /// Run address of a loaded section; null for a debug section, whose `contents` go into the object.
    run: ?u64,
    contents: []const u8 = &.{},
};

/// A symbol at its run address. `code`: a function (`N_FUN`), else data (`N_GSYM`).
pub const Symbol = struct { name: []const u8, address: u64, size: u64, code: bool };

/// Writes the debug object of one linked object, as LLVM's ORC writes it (`DebuggerSupportPlugin.cpp`), which LLDB
/// is known to read: a loaded section's file offset is past the object, so LLDB reads its bytes from the process,
/// and the symbols are stabs.
pub fn write(gpa: std.mem.Allocator, name: []const u8, sections: []const Section, symbols: []const Symbol) ![]u8 {
    const header_len = @sizeOf(macho.mach_header_64);
    const segment_len = @sizeOf(macho.segment_command_64) + sections.len * @sizeOf(macho.section_64);
    const symtab_len = @sizeOf(macho.symtab_command);
    var contents_len: usize = 0;
    for (sections) |s| contents_len = std.mem.alignForward(usize, contents_len, 8) + s.contents.len;
    // `N_SO ""`, `N_SO <name>`, `N_OSO`; per symbol `N_BNSYM`, two `N_FUN` (address, size), `N_ENSYM`; `N_SO`.
    const nsyms = 4 + 4 * symbols.len;
    var strings_len: usize = 1 + name.len + 1;
    for (symbols) |s| strings_len += s.name.len + 1;
    const contents_at = std.mem.alignForward(usize, header_len + segment_len + symtab_len, 8);
    const symbols_at = std.mem.alignForward(usize, contents_at + contents_len, 8);
    const strings_at = symbols_at + nsyms * @sizeOf(macho.nlist_64);
    const total = strings_at + strings_len;
    const out = try gpa.alloc(u8, total);
    @memset(out, 0);

    put(out, 0, macho.mach_header_64{
        .magic = macho.MH_MAGIC_64,
        .cputype = macho.CPU_TYPE_ARM64,
        .cpusubtype = macho.CPU_SUBTYPE_ARM_ALL,
        .filetype = macho.MH_OBJECT,
        .ncmds = 2,
        .sizeofcmds = @intCast(segment_len + symtab_len),
        .flags = 0,
    });
    put(out, header_len, macho.segment_command_64{
        .cmdsize = @intCast(segment_len),
        .segname = @splat(0),
        .vmaddr = 0,
        .vmsize = 0,
        .fileoff = contents_at,
        .filesize = contents_len,
        .maxprot = @bitCast(@as(u32, 7)),
        .initprot = @bitCast(@as(u32, 7)),
        .nsects = @intCast(sections.len),
        .flags = 0,
    });
    var at = contents_at;
    for (sections, 0..) |s, i| {
        var section = s.header;
        section.reloff = 0;
        section.nreloc = 0;
        if (s.run) |run| {
            section.addr = run;
            const past: u32 = @truncate(run);
            section.offset = if (past >= total) past else std.math.maxInt(u32) - 15;
        } else {
            at = std.mem.alignForward(usize, at, 8);
            section.addr = 0;
            section.offset = @intCast(at);
            section.size = s.contents.len;
            section.flags |= macho.S_ATTR_DEBUG;
            @memcpy(out[at..][0..s.contents.len], s.contents);
            at += s.contents.len;
        }
        put(out, header_len + @sizeOf(macho.segment_command_64) + i * @sizeOf(macho.section_64), section);
    }
    put(out, header_len + segment_len, macho.symtab_command{
        .symoff = @intCast(symbols_at),
        .nsyms = @intCast(nsyms),
        .stroff = @intCast(strings_at),
        .strsize = @intCast(strings_len),
    });
    var strings = Strings{ .out = out[strings_at..] };
    var n: usize = 0;
    const stab = struct {
        fn put_(o: []u8, base: usize, index: *usize, strx: u32, kind: u8, sect: u8, desc: u16, value: u64) void {
            var symbol: macho.nlist_64 = std.mem.zeroes(macho.nlist_64);
            symbol.n_strx = strx;
            symbol.n_type = @bitCast(kind);
            symbol.n_sect = sect;
            symbol.n_desc = @bitCast(desc);
            symbol.n_value = value;
            put(o, base + index.* * @sizeOf(macho.nlist_64), symbol);
            index.* += 1;
        }
    }.put_;
    stab(out, symbols_at, &n, 0, macho.N_SO, 0, 0, 0);
    stab(out, symbols_at, &n, strings.add(name), macho.N_SO, 0, 0, 0);
    stab(out, symbols_at, &n, 0, macho.N_OSO, 3, 1, 0);
    for (symbols) |s| {
        const kind: u8 = if (s.code) macho.N_FUN else macho.N_GSYM;
        const strx = strings.add(s.name);
        stab(out, symbols_at, &n, 0, macho.N_BNSYM, 1, 0, s.address);
        stab(out, symbols_at, &n, strx, kind, 1, 0, s.address);
        stab(out, symbols_at, &n, strx, kind, 0, 0, s.size);
        stab(out, symbols_at, &n, 0, macho.N_ENSYM, 1, 0, s.size);
    }
    stab(out, symbols_at, &n, 0, macho.N_SO, 1, 0, 0);
    return out;
}

const Strings = struct {
    out: []u8,
    at: usize = 1,
    fn add(strings: *Strings, s: []const u8) u32 {
        const strx: u32 = @intCast(strings.at);
        @memcpy(strings.out[strings.at..][0..s.len], s);
        strings.at += s.len + 1;
        return strx;
    }
};

fn put(out: []u8, at: usize, value: anytype) void {
    const bytes = std.mem.asBytes(&value);
    @memcpy(out[at..][0..bytes.len], bytes);
}

test "debug object: sections at their run addresses, debug contents, stabs" {
    const t = std.testing;
    var text = std.mem.zeroes(macho.section_64);
    @memcpy(text.sectname[0..6], "__text");
    @memcpy(text.segname[0..6], "__TEXT");
    text.size = 0x40;
    text.flags = macho.S_ATTR_PURE_INSTRUCTIONS;
    var info = std.mem.zeroes(macho.section_64);
    @memcpy(info.sectname[0..12], "__debug_info");
    @memcpy(info.segname[0..7], "__DWARF");
    const sections = [_]Section{
        .{ .header = text, .run = 0x1_2345_0000 },
        .{ .header = info, .run = null, .contents = "dwarf!" },
    };
    const symbols = [_]Symbol{.{ .name = "_main", .address = 0x1_2345_0010, .size = 0x30, .code = true }};
    const bytes = try write(t.allocator, "main.o", &sections, &symbols);
    defer t.allocator.free(bytes);
    const header = std.mem.bytesToValue(macho.mach_header_64, bytes[0..@sizeOf(macho.mach_header_64)]);
    try t.expectEqual(macho.MH_OBJECT, header.filetype);
    const table = @sizeOf(macho.mach_header_64) + @sizeOf(macho.segment_command_64);
    const loaded = std.mem.bytesToValue(macho.section_64, bytes[table..][0..@sizeOf(macho.section_64)]);
    try t.expectEqual(@as(u64, 0x1_2345_0000), loaded.addr);
    try t.expect(loaded.offset >= bytes.len); // read from the process, not the object
    const debug = std.mem.bytesToValue(macho.section_64, bytes[table + @sizeOf(macho.section_64) ..][0..@sizeOf(macho.section_64)]);
    try t.expectEqualStrings("dwarf!", bytes[debug.offset..][0..debug.size]);
    try t.expect(debug.flags & macho.S_ATTR_DEBUG != 0);
    const symtab = std.mem.bytesToValue(macho.symtab_command, bytes[table + 2 * @sizeOf(macho.section_64) ..][0..@sizeOf(macho.symtab_command)]);
    try t.expectEqual(@as(u32, 8), symtab.nsyms);
    const fun = std.mem.bytesToValue(macho.nlist_64, bytes[symtab.symoff + 4 * @sizeOf(macho.nlist_64) ..][0..@sizeOf(macho.nlist_64)]);
    try t.expectEqual(@as(u8, macho.N_FUN), @as(u8, @bitCast(fun.n_type)));
    try t.expectEqual(@as(u64, 0x1_2345_0010), fun.n_value);
    try t.expectEqualStrings("_main", std.mem.sliceTo(bytes[symtab.stroff + fun.n_strx ..], 0));
}
