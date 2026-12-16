//! Reading what the native runner links (docs/ZJIT.md "JIT mode"): Mach-O 64-bit relocatable objects and the `ar`
//! archives (rlibs among them) that hold them. Nothing here trusts its input: rustc, a build script or a C compiler
//! wrote it, so every offset, size and index is checked against the bytes before it is used.

const std = @import("std");
const macho = std.macho;

pub const Error = error{ BadObject, BadArchive, OutOfMemory };

/// A loaded command, section, symbol or relocation may sit at any alignment inside an archive member.
pub const Section = macho.section_64;
pub const Symbol = macho.nlist_64;
pub const Reloc = macho.relocation_info;

pub const Object = struct {
    /// Where the object came from, for messages: a path, or `archive(member)`.
    name: []const u8,
    bytes: []const u8,
    sections: []align(1) const Section,
    symbols: []align(1) const Symbol,
    strings: []const u8,
    /// The indirect symbol table (`LC_DYSYMTAB`), which `S_NON_LAZY_SYMBOL_POINTERS` sections index into.
    indirect: []align(1) const u32,

    pub fn parse(name: []const u8, bytes: []const u8) Error!Object {
        if (bytes.len < @sizeOf(macho.mach_header_64)) return error.BadObject;
        const header = std.mem.bytesToValue(macho.mach_header_64, bytes[0..@sizeOf(macho.mach_header_64)]);
        if (header.magic != macho.MH_MAGIC_64 or header.filetype != macho.MH_OBJECT) return error.BadObject;
        if (header.cputype != macho.CPU_TYPE_ARM64) return error.BadObject;
        var object: Object = .{ .name = name, .bytes = bytes, .sections = &.{}, .symbols = &.{}, .strings = &.{}, .indirect = &.{} };
        var at: usize = @sizeOf(macho.mach_header_64);
        const end = std.math.add(usize, at, header.sizeofcmds) catch return error.BadObject;
        if (end > bytes.len) return error.BadObject;
        for (0..header.ncmds) |_| {
            if (at + @sizeOf(macho.load_command) > end) return error.BadObject;
            const command = std.mem.bytesToValue(macho.load_command, bytes[at..][0..@sizeOf(macho.load_command)]);
            if (command.cmdsize < @sizeOf(macho.load_command) or command.cmdsize > end - at) return error.BadObject;
            const body = bytes[at..][0..command.cmdsize];
            switch (command.cmd) {
                .SEGMENT_64 => {
                    if (body.len < @sizeOf(macho.segment_command_64)) return error.BadObject;
                    const segment = std.mem.bytesToValue(macho.segment_command_64, body[0..@sizeOf(macho.segment_command_64)]);
                    const table = body[@sizeOf(macho.segment_command_64)..];
                    if (@as(u64, segment.nsects) * @sizeOf(macho.section_64) > table.len) return error.BadObject;
                    // One segment holds every section of an object.
                    object.sections = std.mem.bytesAsSlice(Section, table[0 .. segment.nsects * @sizeOf(macho.section_64)]);
                },
                .SYMTAB => {
                    if (body.len < @sizeOf(macho.symtab_command)) return error.BadObject;
                    const symtab = std.mem.bytesToValue(macho.symtab_command, body[0..@sizeOf(macho.symtab_command)]);
                    object.symbols = std.mem.bytesAsSlice(Symbol, try slice(bytes, symtab.symoff, @as(u64, symtab.nsyms) * @sizeOf(macho.nlist_64)));
                    object.strings = try slice(bytes, symtab.stroff, symtab.strsize);
                    // Names are read up to their 0, and passed on as 0-terminated.
                    if (object.strings.len > 0 and object.strings[object.strings.len - 1] != 0) return error.BadObject;
                },
                .DYSYMTAB => {
                    if (body.len < @sizeOf(macho.dysymtab_command)) return error.BadObject;
                    const dysymtab = std.mem.bytesToValue(macho.dysymtab_command, body[0..@sizeOf(macho.dysymtab_command)]);
                    object.indirect = std.mem.bytesAsSlice(u32, try slice(bytes, dysymtab.indirectsymoff, @as(u64, dysymtab.nindirectsyms) * 4));
                },
                else => {},
            }
            at += command.cmdsize;
        }
        for (object.sections) |section| {
            if (!isZerofill(section)) _ = try slice(bytes, section.offset, section.size);
            _ = try slice(bytes, section.reloff, @as(u64, section.nreloc) * @sizeOf(macho.relocation_info));
        }
        return object;
    }

    /// The bytes of a section that has them (not a zero-fill one).
    pub fn contents(object: Object, index: usize) []const u8 {
        const section = object.sections[index];
        if (isZerofill(section)) return &.{};
        return object.bytes[section.offset..][0..section.size];
    }

    pub fn relocs(object: Object, index: usize) []align(1) const Reloc {
        const section = object.sections[index];
        return std.mem.bytesAsSlice(Reloc, object.bytes[section.reloff..][0 .. section.nreloc * @sizeOf(macho.relocation_info)]);
    }

    /// A symbol's name; a bad offset gives an empty name, which resolves to nothing.
    pub fn symbolName(object: Object, symbol: Symbol) []const u8 {
        return stringAt(object.strings, symbol.n_strx);
    }
};

pub fn isZerofill(section: Section) bool {
    return switch (section.flags & macho.SECTION_TYPE) {
        macho.S_ZEROFILL, macho.S_GB_ZEROFILL, macho.S_THREAD_LOCAL_ZEROFILL => true,
        else => false,
    };
}

pub fn sectionType(section: Section) u32 {
    return section.flags & macho.SECTION_TYPE;
}

pub fn isDebug(section: Section) bool {
    return section.flags & macho.S_ATTR_DEBUG != 0;
}

pub fn segmentName(section: *align(1) const Section) []const u8 {
    return std.mem.sliceTo(&section.segname, 0);
}

pub fn sectionName(section: *align(1) const Section) []const u8 {
    return std.mem.sliceTo(&section.sectname, 0);
}

fn slice(bytes: []const u8, offset: u64, len: u64) Error![]const u8 {
    if (offset > bytes.len or len > bytes.len - offset) return error.BadObject;
    return bytes[@intCast(offset)..][0..@intCast(len)];
}

fn stringAt(strings: []const u8, offset: u32) []const u8 {
    if (offset >= strings.len) return "";
    return std.mem.sliceTo(strings[offset..], 0);
}

// ---- Archives -----------------------------------------------------------------------------------------------------

pub const ar_magic = "!<arch>\n";
const header_len = 60;

pub const Member = struct {
    name: []const u8,
    /// The member's bytes, after a BSD long name.
    bytes: []const u8,
};

/// One symbol of an archive's table and the member that defines it, by the offset of the member's header.
pub const Definition = struct { name: []const u8, member: u64 };

pub const Archive = struct {
    bytes: []const u8,

    pub fn open(bytes: []const u8) Error!Archive {
        if (!std.mem.startsWith(u8, bytes, ar_magic)) return error.BadArchive;
        return .{ .bytes = bytes };
    }

    /// The member whose header starts at `offset`.
    pub fn memberAt(archive: Archive, offset: u64) Error!Member {
        const bytes = archive.bytes;
        if (offset < ar_magic.len or offset > bytes.len or bytes.len - offset < header_len) return error.BadArchive;
        const header = bytes[@intCast(offset)..][0..header_len];
        if (!std.mem.eql(u8, header[58..60], "`\n")) return error.BadArchive;
        const size = std.fmt.parseInt(u64, std.mem.trimEnd(u8, header[48..58], " "), 10) catch return error.BadArchive;
        const start = offset + header_len;
        if (size > bytes.len - start) return error.BadArchive;
        var data = bytes[@intCast(start)..][0..@intCast(size)];
        var name = std.mem.trimEnd(u8, header[0..16], " ");
        // BSD: the real name, `n` bytes long, starts the member's data.
        if (std.mem.startsWith(u8, name, "#1/")) {
            const n = std.fmt.parseInt(usize, name[3..], 10) catch return error.BadArchive;
            if (n > data.len) return error.BadArchive;
            name = std.mem.sliceTo(data[0..n], 0);
            data = data[n..];
        } else if (std.mem.endsWith(u8, name, "/") and name.len > 1) {
            name = name[0 .. name.len - 1];
        }
        return .{ .name = name, .bytes = data };
    }

    /// The offset of the member after the one at `offset`, or null at the end.
    pub fn next(archive: Archive, offset: u64) Error!?u64 {
        const bytes = archive.bytes;
        const header = bytes[@intCast(offset)..][0..header_len];
        const size = std.fmt.parseInt(u64, std.mem.trimEnd(u8, header[48..58], " "), 10) catch return error.BadArchive;
        // Members start at even offsets.
        const after = std.mem.alignForward(u64, offset + header_len + size, 2);
        return if (after + header_len <= bytes.len) after else null;
    }

    /// The symbols the archive's table says its members define (BSD `__.SYMDEF`, `__.SYMDEF SORTED`,
    /// `__.SYMDEF_64`). Null if the archive has no such table.
    pub fn symbolTable(archive: Archive, arena: std.mem.Allocator) Error!?[]Definition {
        if (archive.bytes.len < ar_magic.len + header_len) return null;
        const first = try archive.memberAt(ar_magic.len);
        const wide = std.mem.startsWith(u8, first.name, "__.SYMDEF_64");
        if (!wide and !std.mem.startsWith(u8, first.name, "__.SYMDEF")) return null;
        const data = first.bytes;
        const word: usize = if (wide) 8 else 4;
        if (data.len < word) return error.BadArchive;
        const table_len = readWord(data[0..word], wide);
        if (table_len > data.len - word or table_len % (2 * word) != 0) return error.BadArchive;
        const table = data[word..][0..@intCast(table_len)];
        const rest = data[word + table.len ..];
        if (rest.len < word) return error.BadArchive;
        const strings_len = readWord(rest[0..word], wide);
        if (strings_len > rest.len - word) return error.BadArchive;
        const strings = rest[word..][0..@intCast(strings_len)];
        const count = table.len / (2 * word);
        const out = try arena.alloc(Definition, count);
        for (out, 0..) |*definition, i| {
            const entry = table[i * 2 * word ..][0 .. 2 * word];
            const strx = readWord(entry[0..word], wide);
            const name = if (strx < strings.len) std.mem.sliceTo(strings[@intCast(strx)..], 0) else "";
            definition.* = .{ .name = name, .member = readWord(entry[word..], wide) };
        }
        return out;
    }
};

fn readWord(bytes: []const u8, wide: bool) u64 {
    return if (wide) std.mem.readInt(u64, bytes[0..8], .little) else std.mem.readInt(u32, bytes[0..4], .little);
}

/// Whether `bytes` start like a Mach-O 64-bit file (an rlib also holds `lib.rmeta` and other members).
pub fn isMachO64(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == macho.MH_MAGIC_64;
}

test "archive: BSD long names, the symbol table and member walking" {
    const t = std.testing;
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(t.allocator);
    const w = &buffer;
    try w.appendSlice(t.allocator, ar_magic);
    // __.SYMDEF: two entries naming member offsets, then their strings.
    var symdef: std.ArrayList(u8) = .empty;
    defer symdef.deinit(t.allocator);
    const symdef_name = "__.SYMDEF SORTED";
    const member_name = "a_long_member_name.o";
    const symdef_member_len = header_len + symdef_name.len + 20 + 4 + 8;
    const second = ar_magic.len + symdef_member_len;
    for ([_]u32{ 16, 0, second, 4, second }) |v| try symdef.appendSlice(t.allocator, &std.mem.toBytes(v));
    try symdef.appendSlice(t.allocator, &std.mem.toBytes(@as(u32, 8)));
    try symdef.appendSlice(t.allocator, "_a\x00\x00_b\x00\x00");
    try appendMember(t.allocator, w, symdef_name, symdef.items);
    try t.expectEqual(second, w.items.len);
    try appendMember(t.allocator, w, member_name, "data");
    const archive = try Archive.open(w.items);
    const table = (try archive.symbolTable(t.allocator)).?;
    defer t.allocator.free(table);
    try t.expectEqual(@as(usize, 2), table.len);
    try t.expectEqualStrings("_a", table[0].name);
    try t.expectEqualStrings("_b", table[1].name);
    const member = try archive.memberAt(table[0].member);
    try t.expectEqualStrings(member_name, member.name);
    try t.expectEqualStrings("data", member.bytes);
    try t.expectEqual(@as(?u64, second), try archive.next(ar_magic.len));
    try t.expectEqual(@as(?u64, null), try archive.next(second));
    try t.expectError(error.BadArchive, archive.memberAt(w.items.len - 3));
    try t.expectError(error.BadArchive, Archive.open("not an archive"));
}

/// Adds a member to an archive being written: tests build their archives with it.
pub fn appendMember(gpa: std.mem.Allocator, w: *std.ArrayList(u8), name: []const u8, data: []const u8) !void {
    var header: [header_len]u8 = @splat(' ');
    const padded = std.mem.alignForward(usize, name.len, 4);
    _ = std.fmt.bufPrint(header[0..16], "#1/{d}", .{padded}) catch unreachable;
    _ = std.fmt.bufPrint(header[48..58], "{d}", .{padded + data.len}) catch unreachable;
    header[58] = '`';
    header[59] = '\n';
    try w.appendSlice(gpa, &header);
    try w.appendSlice(gpa, name);
    try w.appendNTimes(gpa, 0, padded - name.len);
    try w.appendSlice(gpa, data);
    if (w.items.len % 2 != 0) try w.append(gpa, '\n');
}

test "object: rejects what is not an arm64 relocatable object or runs past its bytes" {
    const t = std.testing;
    try t.expectError(error.BadObject, Object.parse("x", "short"));
    var header: macho.mach_header_64 = .{ .magic = macho.MH_MAGIC_64, .cputype = macho.CPU_TYPE_ARM64, .cpusubtype = 0, .filetype = macho.MH_OBJECT, .ncmds = 1, .sizeofcmds = 400, .flags = 0 };
    try t.expectError(error.BadObject, Object.parse("x", std.mem.asBytes(&header)));
    header.ncmds = 0;
    header.sizeofcmds = 0;
    const empty = try Object.parse("x", std.mem.asBytes(&header));
    try t.expectEqual(@as(usize, 0), empty.sections.len);
    // A string table whose last name does not end.
    var unterminated: extern struct { header: macho.mach_header_64, symtab: macho.symtab_command, strings: [4]u8 } = .{
        .header = header,
        .symtab = .{ .symoff = 0, .nsyms = 0, .stroff = @sizeOf(macho.mach_header_64) + @sizeOf(macho.symtab_command), .strsize = 4 },
        .strings = "\x00_ab".*,
    };
    unterminated.header.ncmds = 1;
    unterminated.header.sizeofcmds = @sizeOf(macho.symtab_command);
    try t.expectError(error.BadObject, Object.parse("x", std.mem.asBytes(&unterminated)));
    unterminated.strings = "\x00_a\x00".*;
    _ = try Object.parse("x", std.mem.asBytes(&unterminated));
    header.cputype = macho.CPU_TYPE_X86_64;
    try t.expectError(error.BadObject, Object.parse("x", std.mem.asBytes(&header)));
}
