//! The native runner's linker (docs/ZJIT.md "JIT mode"): links Mach-O arm64 relocatable objects and the archive
//! members they need into one executable image in memory (zjit's `JitImage`), against the dynamic libraries the
//! process has loaded, and finds `main`. No code is generated here: sections are copied and relocations patched.
//!
//! The image: code first (every object's text, the stubs that reach the dynamic libraries, read-only data, then
//! `__eh_frame`), then data (the GOT, writable data, the thread-local template, zero-fill). Everything sits within
//! one mapping, so `adrp` reaches across it, and its unwind info is one `__unwind_info` table for all of it.

const std = @import("std");
const macho = std.macho;
const pjit = @import("pyrlyn_jit");
const reader = @import("macho.zig");
const tls = @import("tls.zig");
const unwind = @import("unwind.zig");
const debug = @import("debug.zig");

const Object = reader.Object;
const Reloc = macho.relocation_info;
const Arm64 = macho.reloc_type_arm64;

const c = struct {
    extern "c" fn dlsym(handle: ?*anyopaque, name: [*:0]const u8) ?*anyopaque;
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: i64) isize;
    extern "c" fn fstat(fd: c_int, buf: *std.c.Stat) c_int;
    const O_RDONLY = 0;
    const PROT_READ = 1;
    const MAP_PRIVATE = 2;
    /// `RTLD_DEFAULT`: every image the process has loaded.
    const RTLD_DEFAULT: ?*anyopaque = @ptrFromInt(@as(usize, @bitCast(@as(isize, -2))));
};

pub const Error = error{ LinkFailed, OutOfMemory };

pub const Input = struct {
    kind: enum { object, archive },
    path: []const u8,
};

/// What tells a file from any other and from itself after a change, without reading it.
pub const Identity = extern struct {
    dev: u64 = 0,
    ino: u64 = 0,
    size: u64 = 0,
    modified: i64 = 0,
    changed: i64 = 0,

    pub fn of(stat: std.c.Stat) Identity {
        const ns = std.time.ns_per_s;
        return .{
            .dev = @as(u32, @bitCast(stat.dev)),
            .ino = stat.ino,
            .size = @bitCast(stat.size),
            .modified = @as(i64, stat.mtime().sec) *% ns +% stat.mtime().nsec,
            .changed = @as(i64, stat.ctime().sec) *% ns +% stat.ctime().nsec,
        };
    }
};
/// A file as it was mapped.
pub const Seen = struct { bytes: []const u8 = &.{}, identity: Identity = .{} };

/// A linked program, ready to run.
pub const Program = struct {
    image: pjit.JitImage.Image,
    main: *const fn (c_int, [*:null]const ?[*:0]const u8) callconv(.c) c_int,
    /// Static constructors (`__mod_init_func`), in the order a static link would run them.
    initializers: []const Initializer,
    /// Where the linker's GOT and stubs are, for `Linker.registerDebug`.
    layout: Layout,
    /// What a stored image needs besides `Notes`.
    plan: Plan,
    unwind_info: []const u8,
    eh_frame: []const u8,
};

pub const Initializer = *const fn (c_int, [*:null]const ?[*:0]const u8, [*:null]const ?[*:0]const u8) callconv(.c) void;

/// Where a relocation points: at run time, and in its object's own addresses.
const Target = struct { run: u64, original: u64 };

/// The thread-local template's offsets in the data part: initial bytes up to `data_end`, zeroes up to `end`.
pub const Template = struct { start: u64, data_end: u64, end: u64 };

/// Where the linker's own parts of the image are.
pub const Layout = struct { got: u64, stubs: u64 };

/// Where everything goes, before it has addresses: offsets into a code part and a data part.
pub const Plan = struct {
    placements: []const Placement,
    /// Each placement's offset in its part.
    offsets: []const u64,
    code_len: u64,
    data_len: u64,
    /// The data that is not zero ends here.
    data_filled: u64,
    got: u32,
    stubs_at: u64,
    template: ?Template,
    template_alignment: u64,
};

/// What a link that will be stored leaves room for, and what it writes down (`image.zig`).
pub const Keep = struct {
    notes: *Notes,
    /// A smaller program links about as fast as its image loads.
    least: u64,
    /// The room behind the code and behind the data, for the code and data at hand.
    room: *const fn (code_len: u64, data_len: u64) Room,
};
pub const Room = struct { code: u64, data: u64 };

/// No input: a part the linker made itself.
pub const no_input = std.math.maxInt(u32);

/// What relocating an image found that its bytes do not tell: every place that depends on where the image is mapped or
/// on a dynamic library, and every place where one input names what another defines. Addresses are run addresses.
pub const Notes = struct {
    /// An address in the image.
    pointers: std.ArrayList(struct { at: u64, to: u64 }) = .empty,
    /// The address of a symbol outside the image, plus `addend`.
    bounds: std.ArrayList(struct { at: u64, global: u32, addend: i64 }) = .empty,
    uses: std.ArrayList(Use) = .empty,
    descriptors: std.ArrayList(struct { at: u64, offset: u64 }) = .empty,
    /// Why the image cannot be stored, if it cannot.
    refusal: ?[]const u8 = null,

    pub const Use = struct { at: u64, global: u32, input: u32, how: How, addend: i64 };
    /// How a place names its target. `slot`: it loads the address from the GOT, whose entry is a `pointer` of no input:
    /// it tells who needs the entry. `fixed`: in a way that cannot be redone when the target moves.
    pub const How = enum(u4) { pointer, branch, page, page_offset, slot, fixed };

    fn take(notes: *Notes, gpa: std.mem.Allocator, other: *const Notes) Error!void {
        try notes.pointers.appendSlice(gpa, other.pointers.items);
        try notes.bounds.appendSlice(gpa, other.bounds.items);
        try notes.uses.appendSlice(gpa, other.uses.items);
        if (notes.refusal == null) notes.refusal = other.refusal;
    }
};

/// A symbol's index in `Linker.globals` (`none` for a local symbol).
pub const none = std.math.maxInt(u32);

pub const Global = struct {
    name: [:0]const u8,
    /// The name's hash in `Linker.by_name` and `Linker.archive_symbols`.
    hash: u64,
    definition: union(enum) {
        undefined,
        /// A symbol of an object: its index there.
        object: struct { object: u32, symbol: u32 },
        /// An address outside the image: a dynamic library's, or the runner's own.
        absolute: u64,
        /// An address in the stored image these objects are linked into, where another input defines the symbol.
        image: u64,
        /// A tentative definition (`.comm`): zero-fill allocated by the linker.
        common: struct { size: u64, alignment: u8 },
    } = .undefined,
    weak: bool = false,
    /// Defined by more than one loaded object: which one counts depends on their order.
    repeated: bool = false,
    /// Referenced only weakly (`N_WEAK_REF`): it may stay undefined, at address 0.
    weak_reference: bool = true,
    address: u64 = 0,
    got: u32 = none,
    stub: u32 = none,
};

/// Where an object came from: an input's index, and the member's offset if the input is an archive.
pub const Origin = struct { input: u32 = 0, member: u64 = 0 };

pub const Loaded = struct {
    object: Object,
    origin: Origin,
    /// Each section's address in the image, 0 if it is not loaded.
    addresses: []u64,
    /// Each symbol's global, `none` for a local one.
    globals: []u32,
    /// The GOT entries of local symbols, by symbol.
    local_got: std.AutoHashMapUnmanaged(u32, u32) = .empty,
};

pub const Group = enum { text, rodata, eh_frame, data, tdata, tbss, bss };

/// A section of the image: where each loaded section goes, in the order of its group.
pub const Placement = struct { object: u32, section: u32, group: Group };

const Archive = struct {
    path: []const u8,
    input: u32 = 0,
    archive: reader.Archive,
    /// What its members define, with the hash of each name, indexed once every archive is known.
    table: []const reader.Definition,
    hashes: []const u64,
    /// `table` and `hashes` once `indexArchives` has taken them.
    indexed: []const reader.Definition = &.{},
    indexed_hashes: []const u64 = &.{},
    /// Its object members, parsed ahead by `addInputs`, by offset.
    members: []const Member = &.{},
};

/// An archive member parsed ahead, and its external symbols.
const Member = struct { offset: u64, object: Object, ext_syms: []const ExtSym };

fn parsedMember(members: []const Member, offset: u64) ?Member {
    var low: usize = 0;
    var high = members.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (members[mid].offset == offset) return members[mid];
        if (members[mid].offset < offset) low = mid + 1 else high = mid;
    }
    return null;
}

/// A global's name and the hash it has in `Linker.by_name` (and `archive_symbols`), worked out before the serial
/// part of the link looks it up.
pub const Name = struct { name: [:0]const u8 = "", hash: u64 = 0 };

/// An external non-empty symbol of an object, packed so `addParsed` skips local and debug symbols.
const ExtSym = struct { index: u32, name: [:0]const u8, hash: u64 };

/// Looks a key up by the hash it carries, the one the table's own context gives its name.
pub const Prehashed = struct {
    pub fn hash(_: Prehashed, key: anytype) u64 {
        return key.hash;
    }
    pub fn eql(_: Prehashed, key: anytype, stored: []const u8) bool {
        return std.mem.eql(u8, key.name, stored);
    }
};

/// The external non-empty symbols `Linker.addParsed` registers for an object.
fn externalSymbols(allocator: std.mem.Allocator, object: Object) Error![]ExtSym {
    var count: usize = 0;
    for (object.symbols) |symbol| {
        const bits = symbol.n_type.bits;
        if (bits.is_stab == 0 and bits.ext) count += 1;
    }
    const out = try allocator.alloc(ExtSym, count);
    var len: usize = 0;
    for (object.symbols, 0..) |symbol, i| {
        const bits = symbol.n_type.bits;
        if (bits.is_stab != 0 or !bits.ext) continue;
        const of = object.symbolName(symbol);
        if (of.len == 0) continue;
        // The string table ends each name with a 0: the slice's end is one.
        const terminated = of.ptr[0..of.len :0];
        out[len] = .{ .index = @intCast(i), .name = terminated, .hash = std.hash_map.hashString(terminated) };
        len += 1;
    }
    return out[0..len];
}

fn formatMemberName(allocator: std.mem.Allocator, archive_path: []const u8, member_name: []const u8) Error![]const u8 {
    const buf = try allocator.alloc(u8, archive_path.len + 1 + member_name.len + 1);
    @memcpy(buf[0..archive_path.len], archive_path);
    buf[archive_path.len] = '(';
    @memcpy(buf[archive_path.len + 1 ..][0..member_name.len], member_name);
    buf[buf.len - 1] = ')';
    return buf;
}

fn hashNames(allocator: std.mem.Allocator, table: []const reader.Definition) Error![]u64 {
    const hashes = try allocator.alloc(u64, table.len);
    for (table, hashes) |definition, *hash| hash.* = std.hash_map.hashString(definition.name);
    return hashes;
}

/// What an archive without a table defines, read from its members.
fn scanMembers(allocator: std.mem.Allocator, archive: reader.Archive) Error![]reader.Definition {
    var out: std.ArrayList(reader.Definition) = .empty;
    var at: ?u64 = 8;
    while (at) |offset| : (at = archive.next(offset) catch null) {
        const member = archive.memberAt(offset) catch break;
        if (!reader.isMachO64(member.bytes)) continue;
        const object = Object.parse(member.name, member.bytes) catch continue;
        for (object.symbols) |symbol| {
            const bits = symbol.n_type.bits;
            if (bits.is_stab == 0 and bits.ext and (bits.type == .sect or bits.type == .abs))
                try out.append(allocator, .{ .name = object.symbolName(symbol), .member = offset });
        }
    }
    return out.toOwnedSlice(allocator);
}

/// An input as the threads of `addInputs` leave it. Anything missing is redone in order, where it fails with its
/// message.
const Prepared = struct {
    seen: ?Seen = null,
    object: ?Object = null,
    ext_syms: []const ExtSym = &.{},
    archive: ?Archive = null,
};

fn prepare(input: Input, out: *Prepared) void {
    const allocator = std.heap.smp_allocator;
    out.seen = mapFile(input.path) orelse return;
    const bytes = out.seen.?.bytes;
    switch (input.kind) {
        .object => {
            const object = Object.parse(input.path, bytes) catch return;
            out.ext_syms = externalSymbols(allocator, object) catch return;
            out.object = object;
        },
        .archive => {
            const archive = reader.Archive.open(bytes) catch return;
            const listed = archive.symbolTable(allocator) catch return;
            const table = listed orelse scanMembers(allocator, archive) catch return;
            const hashes = hashNames(allocator, table) catch return;
            // Every object member: a program loads most of them, and parsing them here keeps that off the serial link.
            var members: std.ArrayList(Member) = .empty;
            var at: ?u64 = if (bytes.len > reader.ar_magic.len) reader.ar_magic.len else null;
            while (at) |offset| : (at = archive.next(offset) catch null) {
                const member = archive.memberAt(offset) catch break;
                if (!reader.isMachO64(member.bytes)) continue;
                const member_name = formatMemberName(allocator, input.path, member.name) catch return;
                const object = Object.parse(member_name, member.bytes) catch continue;
                const ext_syms = externalSymbols(allocator, object) catch return;
                members.append(allocator, .{ .offset = offset, .object = object, .ext_syms = ext_syms }) catch return;
            }
            out.archive = .{ .path = input.path, .archive = archive, .table = table, .hashes = hashes, .members = members.items };
        },
    }
}

/// The bytes of a file, mapped read-only for the life of the process.
pub fn mapFile(path: []const u8) ?Seen {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    if (path.len >= buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    buffer[path.len] = 0;
    const fd = c.open(buffer[0..path.len :0], c.O_RDONLY);
    if (fd < 0) return null;
    defer _ = c.close(fd);
    var stat: std.c.Stat = undefined;
    if (c.fstat(fd, &stat) != 0 or stat.size < 0) return null;
    if (stat.size == 0) return .{ .identity = .of(stat) };
    const address = c.mmap(null, @intCast(stat.size), c.PROT_READ, c.MAP_PRIVATE, fd, 0);
    if (address == -1) return null;
    return .{ .bytes = @as([*]const u8, @ptrFromInt(@as(usize, @bitCast(address))))[0..@intCast(stat.size)], .identity = .of(stat) };
}

/// Runs `work(context, n)` for every `n` below `count`, on up to `limit` threads (`max_threads` at most), the calling
/// one among them, `batch` at a time. Returns the least `n` whose work failed.
pub fn parallel(limit: usize, count: usize, batch: usize, context: anytype, comptime work: fn (@TypeOf(context), usize) bool) ?usize {
    const none_failed = std.math.maxInt(usize);
    const Shared = struct {
        context: @TypeOf(context),
        count: usize,
        batch: usize,
        next: std.atomic.Value(usize) = .init(0),
        failed: std.atomic.Value(usize) = .init(none_failed),

        fn run(shared: *@This()) void {
            while (true) {
                const start = shared.next.fetchAdd(shared.batch, .monotonic);
                if (start >= shared.count) return;
                for (start..@min(start + shared.batch, shared.count)) |n| {
                    if (!work(shared.context, n)) _ = shared.failed.fetchMin(n, .monotonic);
                }
            }
        }
    };
    var shared: Shared = .{ .context = context, .count = count, .batch = batch };
    var threads: [max_threads - 1]std.Thread = undefined;
    const wanted = @min(limit, max_threads, std.math.divCeil(usize, count, batch) catch 1);
    var started: usize = 0;
    // One that cannot be started leaves its share to the others.
    while (started + 1 < wanted) : (started += 1) {
        threads[started] = std.Thread.spawn(.{}, Shared.run, .{&shared}) catch break;
    }
    shared.run();
    for (threads[0..started]) |thread| thread.join();
    const failed = shared.failed.load(.monotonic);
    return if (failed == none_failed) null else failed;
}

pub const Linker = struct {
    gpa: std.mem.Allocator,
    objects: std.ArrayList(Loaded) = .empty,
    globals: std.ArrayList(Global) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    archives: std.ArrayList(Archive) = .empty,
    /// Archive symbol -> archive and member offset; the first archive that defines a name wins.
    archive_symbols: std.StringHashMapUnmanaged(struct { archive: u32, member: u64 }) = .empty,
    loaded_members: std.AutoHashMapUnmanaged(struct { u32, u64 }, void) = .empty,
    /// Globals that were undefined when found; archives are searched for them.
    pending: std.ArrayList(u32) = .empty,
    /// The files of `addInputs`, by input.
    seen: []const Seen = &.{},
    /// What went wrong, printed by the caller.
    messages: std.ArrayList(u8) = .empty,
    /// How many threads to link on; null for one per core. The result does not depend on it.
    threads: ?usize = null,
    /// Where relocating writes down what a stored image needs, if one is to be stored.
    notes: ?*Notes = null,

    pub fn threadCount(l: *const Linker) usize {
        return l.threads orelse (std.Thread.getCpuCount() catch 1);
    }

    fn fail(l: *Linker, comptime format: []const u8, args: anytype) Error {
        l.messages.print(l.gpa, format ++ "\n", args) catch {};
        return error.LinkFailed;
    }

    pub fn global(l: *Linker, name: Name) Error!u32 {
        const entry = try l.by_name.getOrPutAdapted(l.gpa, name, Prehashed{});
        if (!entry.found_existing) {
            entry.key_ptr.* = name.name;
            entry.value_ptr.* = @intCast(l.globals.items.len);
            try l.globals.append(l.gpa, .{ .name = name.name, .hash = name.hash });
        }
        return entry.value_ptr.*;
    }

    pub fn addObject(l: *Linker, name: []const u8, bytes: []const u8) Error!void {
        try l.addObjectOf(name, bytes, .{ .input = @intCast(l.objects.items.len) });
    }

    fn addObjectOf(l: *Linker, name: []const u8, bytes: []const u8, origin: Origin) Error!void {
        const object = Object.parse(name, bytes) catch return l.fail("{s}: not a Mach-O arm64 object, or a damaged one", .{name});
        const ext_syms = try externalSymbols(l.gpa, object);
        defer l.gpa.free(ext_syms);
        try l.addParsed(object, ext_syms, origin);
    }

    /// Adds the program's inputs in their order. Each file is mapped, parsed and the names it defines are hashed on
    /// several threads first, every object in an archive included; the link that follows looks the names up.
    pub fn addInputs(l: *Linker, inputs: []const Input) Error!void {
        const prepared = try l.gpa.alloc(Prepared, inputs.len);
        @memset(prepared, .{});
        // An archive is a large share of the work, and the inputs are a few hundred: one at a time.
        _ = parallel(l.threadCount(), inputs.len, 1, .{ inputs, prepared }, struct {
            fn work(context: struct { []const Input, []Prepared }, n: usize) bool {
                prepare(context[0][n], &context[1][n]);
                return true;
            }
        }.work);
        const seen = try l.gpa.alloc(Seen, inputs.len);
        l.seen = seen;
        for (inputs, prepared, 0..) |input, ready, n| {
            seen[n] = ready.seen orelse return l.fail("cannot read `{s}`", .{input.path});
            const bytes = seen[n].bytes;
            switch (input.kind) {
                .object => if (ready.object) |object| try l.addParsed(object, ready.ext_syms, .{ .input = @intCast(n) }) else try l.addObjectOf(input.path, bytes, .{ .input = @intCast(n) }),
                .archive => {
                    if (ready.archive) |archive| try l.archives.append(l.gpa, archive) else try l.addArchive(input.path, bytes);
                    l.archives.items[l.archives.items.len - 1].input = @intCast(n);
                },
            }
        }
    }

    fn addParsed(l: *Linker, object: Object, ext_syms: []const ExtSym, origin: Origin) Error!void {
        const name = object.name;
        const index: u32 = @intCast(l.objects.items.len);
        const globals = try l.gpa.alloc(u32, object.symbols.len);
        @memset(globals, none);
        const addresses = try l.gpa.alloc(u64, object.sections.len);
        @memset(addresses, 0);
        for (ext_syms) |ext| {
            const i = ext.index;
            const symbol = object.symbols[i];
            const bits = symbol.n_type.bits;
            const name_of = ext.name;
            const g = try l.global(.{ .name = name_of, .hash = ext.hash });
            globals[i] = g;
            const entry = &l.globals.items[g];
            const weak = symbol.n_desc.weak_def_or_ref_to_weak;
            switch (bits.type) {
                .sect, .abs => {
                    if (bits.type == .sect and (symbol.n_sect == 0 or symbol.n_sect > object.sections.len))
                        return l.fail("{s}: symbol `{s}` in no section", .{ name, name_of });
                    switch (entry.definition) {
                        .undefined, .common => entry.definition = .{ .object = .{ .object = index, .symbol = i } },
                        .object => |other| {
                            entry.repeated = true;
                            if (entry.weak and !weak) {
                                entry.definition = .{ .object = .{ .object = index, .symbol = i } };
                            } else if (!entry.weak and !weak) {
                                return l.fail("duplicate symbol `{s}` in {s} and {s}", .{ name_of, l.objects.items[other.object].object.name, name });
                            }
                        },
                        .absolute, .image => {},
                    }
                    if (entry.definition == .object and entry.definition.object.object == index) entry.weak = weak;
                },
                .undf => {
                    if (symbol.n_value != 0) {
                        // A common symbol: the largest size and alignment win, a real definition beats it.
                        const alignment: u8 = @intCast(@min((@as(u16, @bitCast(symbol.n_desc)) >> 8) & 0xf, 15));
                        switch (entry.definition) {
                            .undefined => entry.definition = .{ .common = .{ .size = symbol.n_value, .alignment = alignment } },
                            .common => |*common| {
                                common.size = @max(common.size, symbol.n_value);
                                common.alignment = @max(common.alignment, alignment);
                            },
                            else => {},
                        }
                    } else {
                        if (!symbol.n_desc.weak_ref) entry.weak_reference = false;
                        if (entry.definition == .undefined) try l.pending.append(l.gpa, g);
                    }
                },
                else => return l.fail("{s}: symbol `{s}` of an unsupported kind", .{ name, name_of }),
            }
        }
        try l.objects.append(l.gpa, .{ .object = object, .origin = origin, .addresses = addresses, .globals = globals });
    }

    pub fn addArchive(l: *Linker, path: []const u8, bytes: []const u8) Error!void {
        const archive = reader.Archive.open(bytes) catch return l.fail("{s}: not an archive", .{path});
        const listed = archive.symbolTable(l.gpa) catch return l.fail("{s}: a damaged symbol table", .{path});
        const table = listed orelse try scanMembers(l.gpa, archive);
        try l.archives.append(l.gpa, .{ .path = path, .archive = archive, .table = table, .hashes = try hashNames(l.gpa, table) });
    }

    /// Indexes what the archives define, in their order, in tables sized for all of it at once: a program's archives
    /// define hundreds of thousands of symbols, and growing a table hashes every name in it again.
    fn indexArchives(l: *Linker) Error!void {
        var total: usize = 0;
        for (l.archives.items) |archive| total += archive.table.len;
        try l.archive_symbols.ensureTotalCapacity(l.gpa, std.math.cast(u32, total) orelse return error.OutOfMemory);
        // Most of what the archives define is loaded, and becomes a global.
        const globals = std.math.cast(u32, l.globals.items.len + total) orelse return error.OutOfMemory;
        try l.by_name.ensureTotalCapacity(l.gpa, globals);
        try l.globals.ensureTotalCapacity(l.gpa, globals);
        for (l.archives.items, 0..) |archive, index| {
            for (archive.table, archive.hashes) |definition, hash| {
                const entry = l.archive_symbols.getOrPutAssumeCapacityAdapted(.{ .name = definition.name, .hash = hash }, Prehashed{});
                if (!entry.found_existing) {
                    entry.key_ptr.* = definition.name;
                    entry.value_ptr.* = .{ .archive = @intCast(index), .member = definition.member };
                }
            }
            l.archives.items[index].indexed = archive.table;
            l.archives.items[index].indexed_hashes = archive.hashes;
            l.archives.items[index].table = &.{};
            l.archives.items[index].hashes = &.{};
        }
    }

    /// Loads the archive members that define what is still undefined, until nothing more is found.
    pub fn resolveArchives(l: *Linker, arena: std.mem.Allocator) Error!void {
        try l.indexArchives();
        while (l.pending.pop()) |g| {
            if (l.globals.items[g].definition != .undefined) continue;
            const wanted = l.globals.items[g];
            const found = l.archive_symbols.getAdapted(Name{ .name = wanted.name, .hash = wanted.hash }, Prehashed{}) orelse continue;
            const key = .{ found.archive, found.member };
            if ((try l.loaded_members.getOrPut(l.gpa, key)).found_existing) continue;
            const archive = l.archives.items[found.archive];
            const member = archive.archive.memberAt(found.member) catch
                return l.fail("{s}: a damaged member at offset {d}", .{ archive.path, found.member });
            if (!reader.isMachO64(member.bytes)) continue;
            if (parsedMember(archive.members, found.member)) |parsed| {
                try l.addParsed(parsed.object, parsed.ext_syms, .{ .input = archive.input, .member = found.member });
            } else {
                const name = try formatMemberName(arena, archive.path, member.name);
                try l.addObjectOf(name, member.bytes, .{ .input = archive.input, .member = found.member });
            }
        }
    }

    /// Gives every symbol still undefined an address outside the image: the runner's own, or a dynamic library's.
    pub fn resolveDynamic(l: *Linker) Error!void {
        var missing: usize = 0;
        for (l.globals.items) |*g| {
            if (g.definition != .undefined) continue;
            if (try outsideAddress(g.name)) |address| {
                g.definition = .{ .absolute = address };
                continue;
            }
            if (g.weak_reference) {
                g.definition = .{ .absolute = 0 };
                continue;
            }
            missing += 1;
            if (missing <= max_missing_listed) l.messages.print(l.gpa, "undefined symbol `{s}`\n", .{g.name}) catch {};
        }
        if (missing > max_missing_listed) l.messages.print(l.gpa, "and {d} more undefined symbols\n", .{missing - max_missing_listed}) catch {};
        if (missing > 0) return error.LinkFailed;
    }

    // ---- Layout and relocation ----------------------------------------------------------------------------------

    /// Lays the loaded objects out in a fresh image, relocates them, sets up their thread-locals and registers their
    /// unwind info. The process runs the result: one program per process.
    pub fn finish(l: *Linker, arena: std.mem.Allocator) Error!Program {
        return l.finishKeeping(arena, null);
    }

    /// `finish`, which also leaves room in the image and writes down what storing it takes, unless it is too small.
    pub fn finishKeeping(l: *Linker, arena: std.mem.Allocator, keep: ?Keep) Error!Program {
        const p = try l.plan(arena);
        var room: Room = .{ .code = 0, .data = 0 };
        if (keep) |k| if (p.code_len + p.data_len >= k.least) {
            l.notes = k.notes;
            room = k.room(p.code_len, p.data_len);
        };
        const image = pjit.JitImage.allocImage(@intCast(p.code_len + room.code), @intCast(p.data_len + room.data)) catch
            return l.fail("cannot map {d} MiB for the program", .{(p.code_len + p.data_len) >> 20});
        errdefer image.release();
        const code_base = @intFromPtr(image.code().ptr);
        const data_base = @intFromPtr(image.data().ptr);
        const layout: Layout = .{ .got = data_base, .stubs = code_base + p.stubs_at };
        l.settleSections(p, code_base, data_base);
        l.settleGlobals(data_base);
        try l.fill(image, p, layout);

        // Thread-locals: the image's descriptors point at the runner's thunk, with the image's key and offsets into
        // its template.
        if (l.hasThreadLocals(p.placements)) {
            const t: Template = p.template orelse .{ .start = p.data_len, .data_end = p.data_len, .end = p.data_len };
            const template = image.data()[@intCast(t.start)..@intCast(t.data_end)];
            const key = tls.setup(template, @intCast(t.end - t.start), @intCast(p.template_alignment)) catch return l.fail("cannot set up the program's thread-locals", .{});
            try l.fillDescriptors(p.placements, data_base + t.start, data_base + t.end, key);
        }

        const tables = try l.unwindTables(arena, p.placements, layout, code_base, code_base, p.code_len);
        unwind.register(&.{.{ .code = image.code()[0..@intCast(p.code_len)], .base = code_base, .unwind_info = tables.info, .eh_frame = tables.eh_frame }}) catch
            return l.fail("libunwind refused the program's unwind info", .{});
        seal(image, &.{.{ .at = 0, .len = p.code_len }}) catch return l.fail("cannot make the program's code executable", .{});

        var initializers: std.ArrayList(Initializer) = .empty;
        for (l.objects.items) |loaded| {
            for (loaded.object.sections, 0..) |section, s| {
                if (reader.sectionType(section) != macho.S_MOD_INIT_FUNC_POINTERS or loaded.addresses[s] == 0) continue;
                const pointers: [*]align(1) const u64 = @ptrFromInt(loaded.addresses[s]);
                for (pointers[0..@intCast(section.size / 8)]) |pointer| try initializers.append(arena, @ptrFromInt(pointer));
            }
        }
        const main = l.by_name.get("_main") orelse return l.fail("the program defines no `main`", .{});
        const main_address = l.globals.items[main].address;
        if (main_address == 0) return l.fail("the program defines no `main`", .{});
        return .{ .image = image, .main = @ptrFromInt(main_address), .initializers = initializers.items, .layout = layout, .plan = p, .unwind_info = tables.info, .eh_frame = tables.eh_frame };
    }

    /// Lays the loaded objects out: the code part, then the data part, each from offset 0.
    pub fn plan(l: *Linker, arena: std.mem.Allocator) Error!Plan {
        const counts = try l.countIndirections(arena);

        // Where each loaded section goes, by group, in the order of the objects.
        var placements: std.ArrayList(Placement) = .empty;
        for (l.objects.items, 0..) |loaded, o| {
            for (loaded.object.sections, 0..) |section, s| {
                if (!loads(section)) continue;
                try placements.append(arena, .{ .object = @intCast(o), .section = @intCast(s), .group = groupOf(&loaded.object.sections[s]) });
            }
        }
        std.sort.pdq(Placement, placements.items, {}, struct {
            fn lessThan(_: void, a: Placement, b: Placement) bool {
                if (a.group != b.group) return @backingInt(a.group) < @backingInt(b.group);
                if (a.object != b.object) return a.object < b.object;
                return a.section < b.section;
            }
        }.lessThan);

        // Offsets in the code part and in the data part; the data part follows the code once its size is known.
        const offsets = try arena.alloc(u64, placements.items.len);
        var code_len: u64 = 0;
        var data_len: u64 = @as(u64, counts.got) * 8;
        var text_end: u64 = 0;
        var stubs_at: ?u64 = null;
        const tlv_alignment = l.maxAlignment(placements.items, .tdata, .tbss);
        var tlv: ?Template = null;
        var filled: u64 = data_len;
        for (placements.items, offsets) |p, *offset| {
            const section = l.objects.items[p.object].object.sections[p.section];
            const in_code = isCode(p.group);
            if (p.group != .text and stubs_at == null) {
                text_end = code_len;
                stubs_at = std.mem.alignForward(u64, code_len, 4);
                code_len = stubs_at.? + @as(u64, counts.stubs) * stub_len;
            }
            if ((p.group == .tdata or p.group == .tbss) and tlv == null) {
                // The template starts at its largest alignment, so offsets in it keep every variable aligned.
                data_len = std.mem.alignForward(u64, data_len, tlv_alignment);
                tlv = .{ .start = data_len, .data_end = data_len, .end = data_len };
            }
            const cursor = if (in_code) &code_len else &data_len;
            cursor.* = std.mem.alignForward(u64, cursor.*, sectionAlignment(section));
            offset.* = cursor.*;
            cursor.* += section.size;
            if (p.group == .data or p.group == .tdata) filled = data_len;
            if (p.group == .tdata) tlv.?.data_end = data_len;
            if (p.group == .tdata or p.group == .tbss) tlv.?.end = data_len;
        }
        if (stubs_at == null) {
            text_end = code_len;
            stubs_at = std.mem.alignForward(u64, code_len, 4);
            code_len = stubs_at.? + @as(u64, counts.stubs) * stub_len;
        }
        // Common symbols at the end of the zero-fill.
        for (l.globals.items) |*g| switch (g.definition) {
            .common => |common| {
                data_len = std.mem.alignForward(u64, data_len, @as(u64, 1) << @intCast(common.alignment));
                g.address = data_len; // an offset until the image exists
                data_len += common.size;
            },
            else => {},
        };
        // A call reaches 128 MiB either way, and the stubs follow the text.
        if (code_len > max_branch and stubs_at.? + @as(u64, counts.stubs) * stub_len > max_branch)
            return l.fail("the program's code is {d} MiB; a call of the runner reaches 128 MiB", .{text_end >> 20});
        return .{
            .placements = placements.items,
            .offsets = offsets,
            .code_len = code_len,
            .data_len = data_len,
            .data_filled = filled,
            .got = counts.got,
            .stubs_at = stubs_at.?,
            .template = tlv,
            .template_alignment = tlv_alignment,
        };
    }

    pub fn settleSections(l: *Linker, p: Plan, code_base: u64, data_base: u64) void {
        for (p.placements, p.offsets) |at, offset| {
            l.objects.items[at.object].addresses[at.section] = (if (isCode(at.group)) code_base else data_base) + offset;
        }
    }

    /// Gives the globals their addresses, once the sections have theirs.
    pub fn settleGlobals(l: *Linker, data_base: u64) void {
        for (l.globals.items) |*g| {
            g.address = switch (g.definition) {
                .undefined => unreachable,
                .absolute, .image => |address| address,
                .common => data_base + g.address,
                .object => |at| localAddress(l.objects.items[at.object], at.symbol),
            };
        }
    }

    /// Writes the GOT, the stubs and every section, relocated, into an image open for writing.
    pub fn fill(l: *Linker, image: pjit.JitImage.Image, p: Plan, layout: Layout) Error!void {
        const got = @as([*]u64, @ptrFromInt(layout.got))[0..p.got];
        for (l.objects.items) |loaded| {
            var locals = loaded.local_got.iterator();
            while (locals.next()) |entry| {
                got[entry.value_ptr.*] = localAddress(loaded, entry.key_ptr.*);
                if (l.notes) |notes| if (isInside(loaded, entry.key_ptr.*))
                    try notes.pointers.append(std.heap.smp_allocator, .{ .at = layout.got + @as(u64, entry.value_ptr.*) * 8, .to = got[entry.value_ptr.*] });
            }
        }
        for (l.globals.items, 0..) |g, n| {
            if (g.got != none) {
                got[g.got] = g.address;
                if (l.notes) |notes| try l.notePointer(notes, .{ .global = @intCast(n) }, no_input, layout.got + @as(u64, g.got) * 8, 0);
            }
            if (g.stub != none) writeStub(layout.stubs + g.stub * stub_len, layout.got + g.got * 8);
        }
        try l.placeAll(image, p.placements, layout);
    }

    pub fn hasThreadLocals(l: *Linker, placements: []const Placement) bool {
        for (placements) |p| {
            if (reader.sectionType(l.objects.items[p.object].object.sections[p.section]) == macho.S_THREAD_LOCAL_VARIABLES) return true;
        }
        return false;
    }

    /// Turns the thread-local descriptors, which hold the address of a variable's initial value, into the runner's.
    pub fn fillDescriptors(l: *Linker, placements: []const Placement, template_base: u64, template_end: u64, key: usize) Error!void {
        for (placements) |p| {
            const loaded = l.objects.items[p.object];
            const section = loaded.object.sections[p.section];
            if (reader.sectionType(section) != macho.S_THREAD_LOCAL_VARIABLES) continue;
            if (section.size % @sizeOf(tls.Descriptor) != 0) return l.fail("{s}: a thread-local descriptor table of {d} bytes", .{ loaded.object.name, section.size });
            const table: [*]align(1) tls.Descriptor = @ptrFromInt(loaded.addresses[p.section]);
            for (table[0..@intCast(section.size / @sizeOf(tls.Descriptor))]) |*descriptor| {
                const init = descriptor.offset;
                if (init < template_base or init > template_end) return l.fail("{s}: a thread-local whose initial value is outside the template", .{loaded.object.name});
                descriptor.* = .{ .thunk = @ptrCast(&tls.thunk), .key = key, .offset = init - template_base };
                if (l.notes) |notes| try notes.descriptors.append(std.heap.smp_allocator, .{ .at = @intFromPtr(descriptor), .offset = init - template_base });
            }
        }
    }

    /// Copies every loaded section into the image and relocates it. Each section is its own work, which reads only
    /// the linker's finished tables: a program of thousands of objects is placed on several threads.
    fn placeAll(l: *Linker, image: pjit.JitImage.Image, placements: []const Placement, layout: Layout) Error!void {
        const none_failed = std.math.maxInt(usize);
        const Shared = struct {
            linker: *const Linker,
            image: pjit.JitImage.Image,
            placements: []const Placement,
            layout: Layout,
            next: std.atomic.Value(usize) = .init(0),
            failed: std.atomic.Value(usize) = .init(none_failed),
            workers: std.atomic.Value(usize) = .init(0),
            notes: [max_threads]Notes = @splat(.{}),

            fn run(shared: *@This()) void {
                // A `MAP_JIT` image is writable only in a thread's own write window; entering it once per worker avoids
                // an APRR/ISB pipeline flush on every section.
                shared.image.beginWrite() catch {
                    _ = shared.failed.fetchMin(0, .monotonic);
                    return;
                };
                var quiet = shared.linker.*;
                quiet.gpa = .failing;
                quiet.messages = .empty;
                if (shared.linker.notes != null) quiet.notes = &shared.notes[shared.workers.fetchAdd(1, .monotonic)];
                while (true) {
                    const start = shared.next.fetchAdd(64, .monotonic);
                    if (start >= shared.placements.len) return;
                    for (start..@min(start + 64, shared.placements.len)) |n| {
                        quiet.place(shared.placements[n], shared.layout) catch {
                            _ = shared.failed.fetchMin(n, .monotonic);
                        };
                    }
                }
            }
        };
        var shared: Shared = .{ .linker = l, .image = image, .placements = placements, .layout = layout };
        var threads: [max_threads - 1]std.Thread = undefined;
        const wanted = @min(l.threadCount(), max_threads, std.math.divCeil(usize, placements.len, 64) catch 1);
        var started: usize = 0;
        while (started + 1 < wanted) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, Shared.run, .{&shared}) catch break;
        }
        shared.run();
        for (threads[0..started]) |thread| thread.join();
        const failed = shared.failed.load(.monotonic);
        if (failed != none_failed) {
            image.beginWrite() catch return l.fail("cannot write the program's code", .{});
            try l.place(placements[failed], layout);
            return l.fail("cannot place section {d} of {s}", .{ placements[failed].section, l.objects.items[placements[failed].object].object.name });
        }
        if (l.notes) |notes| for (&shared.notes) |*own| {
            try notes.take(std.heap.smp_allocator, own);
            own.pointers.deinit(std.heap.smp_allocator);
            own.bounds.deinit(std.heap.smp_allocator);
            own.uses.deinit(std.heap.smp_allocator);
        };
    }

    /// What a relocation names: a global, or an address its own object gives.
    const Named = union(enum) { global: u32, own: bool };

    fn named(loaded: Loaded, r: Reloc) Named {
        if (r.r_extern == 0) return .{ .own = loaded.addresses[r.r_symbolnum - 1] != 0 };
        const g = loaded.globals[r.r_symbolnum];
        return if (g != none) .{ .global = g } else .{ .own = isInside(loaded, r.r_symbolnum) };
    }

    /// Whether `of` is an address in the image, which moves with it; not a constant or a dynamic library's.
    fn isMoving(l: *const Linker, of: Named) bool {
        return switch (of) {
            .own => |inside| inside,
            .global => |g| switch (l.globals.items[g].definition) {
                .image, .common => true,
                .object => |at| isInside(l.objects.items[at.object], at.symbol),
                .absolute, .undefined => false,
            },
        };
    }

    /// Writes down that `input` names `of` at `at`, if another input defines it.
    fn noteUse(l: *const Linker, notes: *Notes, of: Named, input: u32, at: u64, how: Notes.How, addend: i64) Error!void {
        const g = switch (of) {
            .own => return,
            .global => |g| g,
        };
        switch (l.globals.items[g].definition) {
            .object => |by| if (l.objects.items[by.object].origin.input == input) return,
            .image => {},
            .absolute, .common, .undefined => return,
        }
        try notes.uses.append(std.heap.smp_allocator, .{ .at = at, .global = g, .input = input, .how = if (l.isMoving(of)) how else .fixed, .addend = addend });
    }

    /// An absolute 8-byte address at `at`.
    fn notePointer(l: *const Linker, notes: *Notes, of: Named, input: u32, at: u64, addend: i64) Error!void {
        const gpa = std.heap.smp_allocator;
        if (l.isMoving(of)) {
            const to = switch (of) {
                .global => |g| l.globals.items[g].address +% @as(u64, @bitCast(addend)),
                .own => std.mem.readInt(u64, @as(*const [8]u8, @ptrFromInt(at)), .little),
            };
            try notes.pointers.append(gpa, .{ .at = at, .to = to });
        } else switch (of) {
            .global => |g| if (l.globals.items[g].definition == .absolute) try notes.bounds.append(gpa, .{ .at = at, .global = g, .addend = addend }),
            .own => {},
        }
        try l.noteUse(notes, of, input, at, .pointer, addend);
    }

    /// An instruction that reaches `of` relative to itself: the same wherever the image is, if the target is in it.
    fn noteReach(l: *const Linker, notes: *Notes, of: Named, input: u32, at: u64, how: Notes.How, addend: i64) Error!void {
        if (!l.isMoving(of)) notes.refusal = "code reaches an address outside the image directly";
        try l.noteUse(notes, of, input, at, how, addend);
    }

    fn place(l: *Linker, p: Placement, layout: Layout) Error!void {
        const loaded = l.objects.items[p.object];
        const at = loaded.addresses[p.section];
        const bytes = loaded.object.contents(p.section);
        const size: usize = @intCast(loaded.object.sections[p.section].size);
        const into = @as([*]u8, @ptrFromInt(at))[0..size];
        // Zero-fill has no contents: the fresh image is zero already.
        if (bytes.len > 0) @memcpy(into[0..bytes.len], bytes);
        try l.relocate(loaded, p.section, into, at, layout);
        if (reader.sectionType(loaded.object.sections[p.section]) == macho.S_NON_LAZY_SYMBOL_POINTERS)
            try l.fillSymbolPointers(loaded, p.section);
    }

    /// Registers each object that has debug info with debuggers (`debug.zig`). Call after `finish`.
    pub fn registerDebug(l: *Linker, arena: std.mem.Allocator, layout: Layout) Error!void {
        for (l.objects.items) |loaded| {
            var sections: std.ArrayList(debug.Section) = .empty;
            var has_debug = false;
            for (loaded.object.sections, 0..) |section, s| {
                if (loaded.addresses[s] != 0) {
                    try sections.append(arena, .{ .header = section, .run = loaded.addresses[s] });
                } else if (reader.isDebug(section) and std.mem.eql(u8, reader.segmentName(&section), "__DWARF")) {
                    const copy = try arena.dupe(u8, loaded.object.contents(s));
                    try l.relocateAs(loaded, s, copy, 0, layout, true);
                    try sections.append(arena, .{ .header = section, .run = null, .contents = copy });
                    has_debug = true;
                }
            }
            if (!has_debug) continue;
            const symbols = try debugSymbols(arena, loaded);
            const bytes = debug.write(arena, loaded.object.name, sections.items, symbols) catch return error.OutOfMemory;
            debug.register(arena, bytes) catch return error.OutOfMemory;
        }
    }

    /// Gives the globals that need them a GOT entry (an address loaded from memory) or a stub (a call that leaves the
    /// image, through a GOT entry). Scans each object's relocations in parallel, then assigns indices in deterministic
    /// order so the linked image does not depend on thread count.
    fn countIndirections(l: *Linker, arena: std.mem.Allocator) Error!struct { got: u32, stubs: u32 } {
        const flag_got: u8 = 1;
        const flag_stub: u8 = 2;
        const global_flags = try arena.alloc(std.atomic.Value(u8), l.globals.items.len);
        for (global_flags) |*f| f.* = .init(0);
        const local_refs = try arena.alloc([]const u32, l.objects.items.len);
        @memset(local_refs, &.{});

        const Context = struct {
            objects: []const Loaded,
            globals: []const Global,
            global_flags: []std.atomic.Value(u8),
            local_refs: [][]const u32,
        };
        const failed = parallel(l.threadCount(), l.objects.items.len, 32, Context{
            .objects = l.objects.items,
            .globals = l.globals.items,
            .global_flags = global_flags,
            .local_refs = local_refs,
        }, struct {
            fn work(ctx: Context, o: usize) bool {
                const loaded = ctx.objects[o];
                var locals: std.ArrayList(u32) = .empty;
                for (loaded.object.sections, 0..) |section, s| {
                    const compact = isCompactUnwind(section);
                    if (!loads(section) and !compact) continue;
                    for (loaded.object.relocs(s)) |r| {
                        if (r.r_extern == 0 or r.r_type > max_reloc_type) continue;
                        if (r.r_symbolnum >= loaded.globals.len) return false;
                        const g = loaded.globals[r.r_symbolnum];
                        const kind: Arm64 = @fromBackingInt(@intCast(r.r_type));
                        const stub = g != none and kind == .ARM64_RELOC_BRANCH26 and ctx.globals[g].definition == .absolute;
                        const indirect = stub or switch (kind) {
                            .ARM64_RELOC_GOT_LOAD_PAGE21, .ARM64_RELOC_GOT_LOAD_PAGEOFF12, .ARM64_RELOC_POINTER_TO_GOT, .ARM64_RELOC_TLVP_LOAD_PAGE21, .ARM64_RELOC_TLVP_LOAD_PAGEOFF12 => true,
                            // A personality routine, which `__unwind_info` names through a pointer.
                            .ARM64_RELOC_UNSIGNED => compact and @mod(r.r_address, compact_entry_len) == personality_at,
                            else => false,
                        };
                        if (!indirect) continue;
                        if (g == none) {
                            locals.append(std.heap.smp_allocator, r.r_symbolnum) catch return false;
                        } else {
                            const bits = flag_got | (if (stub) flag_stub else 0);
                            const prev = ctx.global_flags[g].load(.monotonic);
                            if ((prev & bits) != bits) _ = ctx.global_flags[g].fetchOr(bits, .monotonic);
                        }
                    }
                }
                if (locals.items.len > 0) ctx.local_refs[o] = locals.items;
                return true;
            }
        }.work);
        if (failed) |o| {
            const loaded = l.objects.items[o];
            for (loaded.object.sections, 0..) |section, s| {
                const compact = isCompactUnwind(section);
                if (!loads(section) and !compact) continue;
                for (loaded.object.relocs(s)) |r| {
                    if (r.r_extern == 0 or r.r_type > max_reloc_type) continue;
                    if (r.r_symbolnum >= loaded.globals.len)
                        return l.fail("{s}: a relocation names symbol {d}, which does not exist", .{ loaded.object.name, r.r_symbolnum });
                }
            }
            return error.OutOfMemory;
        }

        var got: u32 = 0;
        var stubs: u32 = 0;
        for (l.globals.items, global_flags) |*entry, *flag| {
            const bits = flag.load(.monotonic);
            if (bits == 0) continue;
            entry.got = got;
            got += 1;
            if (bits & flag_stub != 0) {
                entry.stub = stubs;
                stubs += 1;
            }
        }
        for (l.objects.items, local_refs) |*loaded, refs| {
            if (refs.len == 0) continue;
            for (refs) |sym| {
                const local = try loaded.local_got.getOrPut(l.gpa, sym);
                if (!local.found_existing) {
                    local.value_ptr.* = got;
                    got += 1;
                }
            }
        }
        return .{ .got = got, .stubs = stubs };
    }

    fn maxAlignment(l: *Linker, placements: []const Placement, a: Group, b: Group) u64 {
        var out: u64 = 1;
        for (placements) |p| {
            if (p.group == a or p.group == b) out = @max(out, sectionAlignment(l.objects.items[p.object].object.sections[p.section]));
        }
        return out;
    }

    /// A symbol's run address. The bytes of a relocation that names a symbol hold only the addend, never the
    /// symbol's address in the object: `original` is 0.
    fn symbolTarget(l: *Linker, loaded: Loaded, index: u32) Target {
        const g = loaded.globals[index];
        return .{ .run = if (g != none) l.globals.items[g].address else localAddress(loaded, index), .original = 0 };
    }

    /// The target of a relocation: a symbol (`r_extern`), or a section by its ordinal.
    fn target(l: *Linker, loaded: Loaded, r: Reloc, in_debug: bool) Error!Target {
        if (r.r_extern != 0) {
            if (r.r_symbolnum >= loaded.object.symbols.len) return l.fail("{s}: a relocation names symbol {d}, which does not exist", .{ loaded.object.name, r.r_symbolnum });
            return l.symbolTarget(loaded, r.r_symbolnum);
        }
        if (r.r_symbolnum == 0 or r.r_symbolnum > loaded.object.sections.len) return l.fail("{s}: a relocation names section {d}, which does not exist", .{ loaded.object.name, r.r_symbolnum });
        const s = r.r_symbolnum - 1;
        const run = loaded.addresses[s];
        if (run == 0 and in_debug) return .{ .run = loaded.object.sections[s].addr, .original = loaded.object.sections[s].addr };
        if (run == 0 and loaded.object.sections[s].size != 0) return l.fail("{s}: a relocation into `{s}`, which is not loaded", .{ loaded.object.name, reader.sectionName(&loaded.object.sections[s]) });
        return .{ .run = run, .original = loaded.object.sections[s].addr };
    }

    /// The GOT entry of a relocation's symbol.
    fn gotEntry(l: *Linker, loaded: Loaded, r: Reloc, layout: Layout) Error!u64 {
        if (r.r_extern == 0) return l.fail("{s}: a GOT relocation that names no symbol", .{loaded.object.name});
        if (r.r_symbolnum >= loaded.globals.len)
            return l.fail("{s}: a relocation names symbol {d}, which does not exist", .{ loaded.object.name, r.r_symbolnum });
        const g = loaded.globals[r.r_symbolnum];
        const index = if (g != none) l.globals.items[g].got else loaded.local_got.get(r.r_symbolnum) orelse none;
        if (index == none) return l.fail("{s}: a GOT relocation the linker gave no entry", .{loaded.object.name});
        return layout.got + @as(u64, index) * 8;
    }

    /// Applies the relocations of section `s` of `loaded` to `bytes`, which run at `address`.
    fn relocate(l: *Linker, loaded: Loaded, s: usize, bytes: []u8, address: u64, layout: Layout) Error!void {
        return l.relocateAs(loaded, s, bytes, address, layout, false);
    }

    /// `debug`: the section is debug info, whose references to other debug sections, which are not loaded, keep the
    /// object's addresses.
    fn relocateAs(l: *Linker, loaded: Loaded, s: usize, bytes: []u8, address: u64, layout: Layout, in_debug: bool) Error!void {
        const relocs = loaded.object.relocs(s);
        const name = loaded.object.name;
        const input = loaded.origin.input;
        var addend: i64 = 0;
        var i: usize = 0;
        while (i < relocs.len) : (i += 1) {
            const r = relocs[i];
            if (r.r_type > max_reloc_type) return l.fail("{s}: an arm64 relocation of type {d}, which the runner does not know", .{ name, r.r_type });
            const kind: Arm64 = @fromBackingInt(@intCast(r.r_type));
            if (kind == .ARM64_RELOC_ADDEND) {
                addend = @as(i24, @bitCast(r.r_symbolnum));
                continue;
            }
            const width: usize = @as(usize, 1) << r.r_length;
            if (r.r_address < 0 or @as(usize, @intCast(r.r_address)) + width > bytes.len)
                return l.fail("{s}: a relocation at {d}, past its section", .{ name, r.r_address });
            const at: usize = @intCast(r.r_address);
            const field = bytes[at..][0..width];
            const pc = address + at;
            const this_addend = addend;
            addend = 0;
            switch (kind) {
                .ARM64_RELOC_ADDEND => unreachable,
                .ARM64_RELOC_UNSIGNED => {
                    const content = try readField(l, name, field);
                    const t = try l.target(loaded, r, in_debug);
                    // Extern: the bytes are the addend. A section: they are an address in the object, kept relative.
                    const value = if (r.r_extern != 0) t.run +% content else t.run +% (content -% t.original);
                    try writeField(l, name, field, value);
                    if (l.notes) |notes| {
                        const of = named(loaded, r);
                        if (width == 8) {
                            try l.notePointer(notes, of, input, pc, if (r.r_extern != 0) @bitCast(content) else 0);
                        } else {
                            if (l.isMoving(of)) notes.refusal = "a 32-bit field holds an absolute address";
                            try l.noteUse(notes, of, input, pc, .fixed, 0);
                        }
                    }
                },
                .ARM64_RELOC_SUBTRACTOR => {
                    if (i + 1 >= relocs.len or relocs[i + 1].r_type != @backingInt(Arm64.ARM64_RELOC_UNSIGNED) or relocs[i + 1].r_address != r.r_address)
                        return l.fail("{s}: a SUBTRACTOR relocation not followed by its UNSIGNED", .{name});
                    i += 1;
                    const subtrahend = try l.target(loaded, r, in_debug);
                    const minuend = try l.target(loaded, relocs[i], in_debug);
                    // The bytes hold the addend, plus the object's address of each side that is a section.
                    const content = try readField(l, name, field);
                    const value = (minuend.run -% subtrahend.run) +% (content -% (minuend.original -% subtrahend.original));
                    try writeField(l, name, field, value);
                    if (l.notes) |notes| {
                        const sides = [2]Named{ named(loaded, relocs[i]), named(loaded, r) };
                        if (l.isMoving(sides[0]) != l.isMoving(sides[1])) notes.refusal = "a difference with an address outside the image";
                        for (sides) |of| try l.noteUse(notes, of, input, pc, .fixed, 0);
                    }
                },
                .ARM64_RELOC_BRANCH26 => {
                    if (width != 4) return l.fail("{s}: a BRANCH26 relocation of {d} bytes", .{ name, width });
                    const inst = std.mem.readInt(u32, field[0..4], .little);
                    var to: u64 = undefined;
                    if (r.r_extern != 0) {
                        const g = if (r.r_symbolnum < loaded.globals.len) loaded.globals[r.r_symbolnum] else none;
                        to = if (g != none and l.globals.items[g].stub != none)
                            layout.stubs + l.globals.items[g].stub * stub_len
                        else
                            (try l.target(loaded, r, in_debug)).run;
                        to +%= @bitCast(this_addend);
                    } else {
                        // A section: the instruction already branches to the right place in the object's addresses.
                        const t = try l.target(loaded, r, in_debug);
                        const original_pc = loaded.object.sections[s].addr + at;
                        const displacement: i64 = @as(i26, @bitCast(@as(u26, @truncate(inst)))) * 4;
                        to = t.run +% ((original_pc +% @as(u64, @bitCast(displacement))) -% t.original);
                    }
                    const delta: i64 = @bitCast(to -% pc);
                    if (delta & 3 != 0 or delta < -max_branch or delta >= max_branch)
                        return l.fail("{s}: a call {d} bytes away, beyond the 128 MiB a branch reaches", .{ name, delta });
                    std.mem.writeInt(u32, field[0..4], branchTo(inst, delta), .little);
                    if (l.notes) |notes| {
                        const of = named(loaded, r);
                        const through_stub = of == .global and l.globals.items[of.global].stub != none;
                        if (!through_stub) try l.noteReach(notes, of, input, pc, .branch, this_addend);
                    }
                },
                .ARM64_RELOC_PAGE21, .ARM64_RELOC_GOT_LOAD_PAGE21, .ARM64_RELOC_TLVP_LOAD_PAGE21 => {
                    if (width != 4) return l.fail("{s}: a PAGE21 relocation of {d} bytes", .{ name, width });
                    if (r.r_extern == 0) return l.fail("{s}: a PAGE21 relocation that names no symbol", .{name});
                    const to = if (kind == .ARM64_RELOC_PAGE21) (try l.target(loaded, r, in_debug)).run +% @as(u64, @bitCast(this_addend)) else try l.gotEntry(loaded, r, layout);
                    const pages: i64 = @as(i64, @bitCast(to >> 12)) - @as(i64, @bitCast(pc >> 12));
                    if (pages < -(1 << 20) or pages >= (1 << 20)) return l.fail("{s}: an `adrp` {d} pages away, beyond the 4 GiB it reaches", .{ name, pages });
                    std.mem.writeInt(u32, field[0..4], pageTo(std.mem.readInt(u32, field[0..4], .little), pages), .little);
                    if (l.notes) |notes| if (kind == .ARM64_RELOC_PAGE21) {
                        try l.noteReach(notes, named(loaded, r), input, pc, .page, this_addend);
                    } else try l.noteUse(notes, named(loaded, r), input, pc, .slot, 0);
                },
                .ARM64_RELOC_PAGEOFF12, .ARM64_RELOC_GOT_LOAD_PAGEOFF12, .ARM64_RELOC_TLVP_LOAD_PAGEOFF12 => {
                    if (width != 4) return l.fail("{s}: a PAGEOFF12 relocation of {d} bytes", .{ name, width });
                    if (r.r_extern == 0) return l.fail("{s}: a PAGEOFF12 relocation that names no symbol", .{name});
                    const to = if (kind == .ARM64_RELOC_PAGEOFF12) (try l.target(loaded, r, in_debug)).run +% @as(u64, @bitCast(this_addend)) else try l.gotEntry(loaded, r, layout);
                    var inst = std.mem.readInt(u32, field[0..4], .little);
                    // A thread-local's descriptor is always reached through its pointer here: an `add` that would
                    // compute the descriptor's own address becomes the load of its pointer.
                    if (kind == .ARM64_RELOC_TLVP_LOAD_PAGEOFF12 and isAddImmediate(inst)) inst = 0xf940_0000 | (inst & 0x3ff);
                    inst = patchPageOffset(inst, to & 0xfff) orelse
                        return l.fail("{s}: a PAGEOFF12 relocation of an instruction {x} it cannot fit (offset {x})", .{ name, inst, to & 0xfff });
                    std.mem.writeInt(u32, field[0..4], inst, .little);
                    if (l.notes) |notes| if (kind == .ARM64_RELOC_PAGEOFF12) try l.noteReach(notes, named(loaded, r), input, pc, .page_offset, this_addend);
                },
                .ARM64_RELOC_POINTER_TO_GOT => {
                    const slot = try l.gotEntry(loaded, r, layout);
                    if (l.notes) |notes| try l.noteUse(notes, named(loaded, r), input, pc, .slot, 0);
                    if (r.r_pcrel != 0) {
                        if (width != 4) return l.fail("{s}: a pc-relative POINTER_TO_GOT of {d} bytes", .{ name, width });
                        const delta = std.math.cast(i32, @as(i64, @bitCast(slot -% pc))) orelse return l.fail("{s}: a GOT entry beyond 2 GiB", .{name});
                        std.mem.writeInt(i32, field[0..4], delta, .little);
                    } else {
                        try writeField(l, name, field, slot);
                        if (l.notes) |notes| {
                            if (width == 8) try notes.pointers.append(std.heap.smp_allocator, .{ .at = pc, .to = slot }) else notes.refusal = "a 32-bit field holds an absolute address";
                        }
                    }
                },
            }
        }
    }

    /// A `S_NON_LAZY_SYMBOL_POINTERS` section: each slot takes its symbol's address, from the indirect symbol table.
    fn fillSymbolPointers(l: *Linker, loaded: Loaded, s: usize) Error!void {
        const section = loaded.object.sections[s];
        const slots: [*]align(1) u64 = @ptrFromInt(loaded.addresses[s]);
        for (0..@intCast(section.size / 8)) |k| {
            const at = @as(u64, section.reserved1) + k;
            if (at >= loaded.object.indirect.len) return l.fail("{s}: a symbol pointer past the indirect symbol table", .{loaded.object.name});
            const index = loaded.object.indirect[@intCast(at)];
            if (index & (macho.INDIRECT_SYMBOL_LOCAL | macho.INDIRECT_SYMBOL_ABS) != 0) continue; // relocated as it is
            if (index >= loaded.object.symbols.len) return l.fail("{s}: an indirect symbol {d}, which does not exist", .{ loaded.object.name, index });
            slots[k] = l.symbolTarget(loaded, index).run;
            if (l.notes) |notes| {
                const g = loaded.globals[index];
                const of: Named = if (g != none) .{ .global = g } else .{ .own = isInside(loaded, index) };
                try l.notePointer(notes, of, loaded.origin.input, @intFromPtr(&slots[k]), 0);
            }
        }
    }

    /// Extracts `__compact_unwind` records of one loaded object into `allocator`.
    fn extractCompactUnwind(
        l: *Linker,
        allocator: std.mem.Allocator,
        loaded: Loaded,
        layout: Layout,
        code_base: u64,
        code_len: u64,
        out: *std.ArrayList(unwind.Entry),
    ) Error!void {
        for (loaded.object.sections, 0..) |section, s| {
            if (!isCompactUnwind(section)) continue;
            if (section.size % compact_entry_len != 0) return l.fail("{s}: a `__compact_unwind` of {d} bytes", .{ loaded.object.name, section.size });
            // Relocated in a copy: it is not part of the image.
            const copy = try allocator.dupe(u8, loaded.object.contents(s));
            defer allocator.free(copy);
            try l.relocate(loaded, s, copy, 0, layout);
            const count = copy.len / compact_entry_len;
            const personalities = try allocator.alloc(u64, count);
            defer allocator.free(personalities);
            @memset(personalities, 0);
            for (loaded.object.relocs(s)) |r| {
                if (r.r_extern == 0 or r.r_type != @backingInt(Arm64.ARM64_RELOC_UNSIGNED) or r.r_address < 0 or
                    @as(usize, @intCast(r.r_address)) >= copy.len or @mod(r.r_address, compact_entry_len) != personality_at) continue;
                personalities[@intCast(@divTrunc(r.r_address, compact_entry_len))] = try l.gotEntry(loaded, r, layout);
            }
            try out.ensureUnusedCapacity(allocator, count);
            for (0..count) |e| {
                const record = std.mem.bytesToValue(macho.compact_unwind_entry, copy[e * compact_entry_len ..][0..compact_entry_len]);
                // A function in a section that is not loaded.
                if (record.rangeStart < code_base or record.rangeStart >= code_base + code_len) continue;
                out.appendAssumeCapacity(.{ .start = record.rangeStart, .length = record.rangeLength, .encoding = record.compactUnwindEncoding, .personality_slot = personalities[e], .lsda = record.lsda });
            }
        }
    }

    /// Builds the `__unwind_info` of the code at `code_base` from every object's `__compact_unwind` and `__eh_frame`, its
    /// offsets taken from `base`.
    pub fn unwindTables(l: *Linker, arena: std.mem.Allocator, placements: []const Placement, layout: Layout, base: u64, code_base: u64, code_len: u64) Error!struct { info: []const u8, eh_frame: []const u8 } {
        const per_object = try arena.alloc([]const unwind.Entry, l.objects.items.len);
        @memset(per_object, &.{});
        const Context = struct {
            linker: *const Linker,
            layout: Layout,
            code_base: u64,
            code_len: u64,
            per_object: [][]const unwind.Entry,
        };
        const failed = parallel(l.threadCount(), l.objects.items.len, 32, Context{
            .linker = l,
            .layout = layout,
            .code_base = code_base,
            .code_len = code_len,
            .per_object = per_object,
        }, struct {
            fn work(ctx: Context, o: usize) bool {
                var quiet = ctx.linker.*;
                quiet.gpa = .failing;
                quiet.messages = .empty;
                quiet.notes = null;
                var list: std.ArrayList(unwind.Entry) = .empty;
                quiet.extractCompactUnwind(std.heap.smp_allocator, ctx.linker.objects.items[o], ctx.layout, ctx.code_base, ctx.code_len, &list) catch {
                    list.deinit(std.heap.smp_allocator);
                    return false;
                };
                if (list.items.len > 0) ctx.per_object[o] = list.items;
                return true;
            }
        }.work);
        if (failed) |o| {
            var scratch: std.ArrayList(unwind.Entry) = .empty;
            l.notes = null;
            try l.extractCompactUnwind(arena, l.objects.items[o], layout, code_base, code_len, &scratch);
            return error.OutOfMemory;
        }

        var total: usize = 0;
        for (per_object) |slice| total += slice.len;
        var entries: std.ArrayList(unwind.Entry) = try .initCapacity(arena, total);
        for (per_object) |slice| {
            if (slice.len == 0) continue;
            entries.appendSliceAssumeCapacity(slice);
        }
        // The image's `__eh_frame` is every object's, back to back; DWARF-mode encodings take an FDE's offset in it.
        var eh_start: u64 = 0;
        var eh_end: u64 = 0;
        var fdes: std.AutoHashMapUnmanaged(u64, unwind.Fde) = .empty;
        for (placements) |p| {
            if (p.group != .eh_frame) continue;
            const loaded = l.objects.items[p.object];
            const at = loaded.addresses[p.section];
            const size: usize = @intCast(loaded.object.sections[p.section].size);
            if (eh_start == 0) eh_start = at;
            eh_end = at + size;
            const found = unwind.fdes(arena, @as([*]const u8, @ptrFromInt(at))[0..size], at) catch return l.fail("{s}: a damaged `__eh_frame`", .{loaded.object.name});
            for (found) |fde| {
                const offset = std.math.cast(u32, at - eh_start + fde.offset) orelse return l.fail("the program's `__eh_frame` is over 4 GiB", .{});
                if (offset > unwind.dwarf_offset_mask) return l.fail("the program's `__eh_frame` is over 16 MiB, beyond what `__unwind_info` reaches", .{});
                try fdes.put(arena, fde.pc, .{ .pc = fde.pc, .length = fde.length, .offset = offset });
            }
        }
        if (fdes.count() > 0 or eh_start != 0) {
            for (entries.items) |*entry| {
                const fde = fdes.fetchRemove(entry.start);
                if (entry.encoding & macho.UNWIND_ARM64_MODE_MASK != unwind.dwarf_mode) continue;
                const found = fde orelse return l.fail("a function at {x} whose unwind info is DWARF has no FDE", .{entry.start});
                entry.encoding = (entry.encoding & ~unwind.dwarf_offset_mask) | found.value.offset;
            }
            // A function with an FDE and no compact record, as ld64 does it: a DWARF-mode record.
            var rest = fdes.valueIterator();
            while (rest.next()) |fde| {
                if (fde.pc < code_base or fde.pc >= code_base + code_len) continue;
                try entries.append(arena, .{ .start = fde.pc, .length = std.math.cast(u32, fde.length) orelse continue, .encoding = unwind.dwarf_mode | fde.offset });
            }
        } else {
            for (entries.items) |entry| {
                if (entry.encoding & macho.UNWIND_ARM64_MODE_MASK == unwind.dwarf_mode)
                    return l.fail("a function at {x} whose unwind info is DWARF has no FDE", .{entry.start});
            }
        }
        const table = unwind.build(l.gpa, base, entries.items) catch |err| return l.fail("cannot build the program's unwind info: {s}", .{@errorName(err)});
        return .{ .info = table, .eh_frame = if (eh_start == 0) &.{} else @as([*]const u8, @ptrFromInt(eh_start))[0 .. eh_end - eh_start] };
    }
};

const stub_len = 12;
/// The most threads the linker reads and places its inputs on: mapping files and copying their sections stop getting
/// faster well before a big machine's count of cores.
const max_threads = 8;
pub const max_branch = 128 << 20;
const max_missing_listed = 20;
/// The prefix of an emulated thread-local's control variable, with Mach-O's `_`.
const emutls_control_prefix = "___emutls_v.";
const compact_entry_len = 32;
const personality_at = 16;

pub fn debuggerAttached() bool {
    return debug.traced();
}

/// A part of an image's code.
pub const Range = struct { at: u64, len: u64 };

/// Makes an image's code executable for this thread and flushes the instruction cache over `ranges`, which are all of
/// it: flushing the room left behind the code would only fault it in.
pub fn seal(image: pjit.JitImage.Image, ranges: []const Range) error{ProtectFailed}!void {
    if (comptime !tls.native) return image.endWrite() catch error.ProtectFailed;
    jit.pthread_jit_write_protect_np(1);
    for (ranges) |range| flush(image.code()[@intCast(range.at)..][0..@intCast(range.len)]);
    // What other threads flushed takes effect in this one at a barrier, which a flush ends with.
    if (ranges.len == 0) flush(image.code()[0..@min(4, image.code_len)]);
}

/// Has the processor see code just written.
pub fn flush(code: []const u8) void {
    if (comptime tls.native) jit.sys_icache_invalidate(@ptrCast(@constCast(code.ptr)), code.len);
}
const jit = struct {
    extern "c" fn pthread_jit_write_protect_np(enabled: c_int) void;
    extern "c" fn sys_icache_invalidate(start: *anyopaque, len: usize) void;
};

/// The address of a symbol no object defines: the runner's own, or a loaded dynamic library's. Null if there is none.
pub fn outsideAddress(name: [:0]const u8) error{OutOfMemory}!?u64 {
    if (runtimeSymbol(name)) |address| return address;
    // `dlsym` takes the C name, without Mach-O's `_`.
    if (name.len < 2 or name[0] != '_') return null;
    if (c.dlsym(c.RTLD_DEFAULT, name[1..].ptr)) |address| return @intFromPtr(address);
    // A native thread-local of a dynamic library, named by its emulated control variable.
    if (std.mem.startsWith(u8, name, emutls_control_prefix)) {
        if (c.dlsym(c.RTLD_DEFAULT, name[emutls_control_prefix.len..].ptr)) |descriptor| {
            return @intFromPtr(tls.nativeControl(@ptrCast(@alignCast(descriptor))) catch return error.OutOfMemory);
        }
    }
    return null;
}

/// The symbols the runner itself defines for the program.
fn runtimeSymbol(name: []const u8) ?u64 {
    if (std.mem.eql(u8, name, "__tlv_bootstrap")) return @intFromPtr(&tls.thunk);
    if (std.mem.eql(u8, name, "___emutls_get_address")) return @intFromPtr(&tls.emutlsGetAddress);
    return null;
}

/// Whether a section is copied into the image.
fn loads(section: macho.section_64) bool {
    if (section.size == 0 or reader.isDebug(section) or isCompactUnwind(section)) return false;
    const segment = reader.segmentName(&section);
    if (std.mem.eql(u8, segment, "__LLVM") or std.mem.eql(u8, segment, "__LD")) return false;
    return switch (reader.sectionType(section)) {
        macho.S_SYMBOL_STUBS, macho.S_LAZY_SYMBOL_POINTERS, macho.S_INTERPOSING => false,
        else => true,
    };
}

fn isCompactUnwind(section: macho.section_64) bool {
    return std.mem.eql(u8, reader.segmentName(&section), "__LD") and std.mem.eql(u8, reader.sectionName(&section), "__compact_unwind");
}

fn groupOf(section: *align(1) const macho.section_64) Group {
    switch (reader.sectionType(section.*)) {
        macho.S_THREAD_LOCAL_REGULAR => return .tdata,
        macho.S_THREAD_LOCAL_ZEROFILL => return .tbss,
        macho.S_ZEROFILL, macho.S_GB_ZEROFILL => return .bss,
        else => {},
    }
    if (!std.mem.eql(u8, reader.segmentName(section), "__TEXT")) return .data;
    if (section.flags & (macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS) != 0) return .text;
    if (std.mem.eql(u8, reader.sectionName(section), "__eh_frame")) return .eh_frame;
    return .rodata;
}

/// The symbols an object defines in the image, each as long as the distance to the next in its section.
fn debugSymbols(arena: std.mem.Allocator, loaded: Loaded) Error![]debug.Symbol {
    var symbols: std.ArrayList(debug.Symbol) = .empty;
    for (loaded.object.symbols, 0..) |symbol, i| {
        if (symbol.n_type.bits.is_stab != 0 or symbol.n_type.bits.type != .sect) continue;
        if (localAddress(loaded, @intCast(i)) == 0) continue;
        const s = symbol.n_sect - 1;
        const name = loaded.object.symbolName(symbol);
        if (name.len == 0 or std.mem.startsWith(u8, name, "ltmp") or std.mem.startsWith(u8, name, "l_") or std.mem.startsWith(u8, name, "L")) continue;
        const section = loaded.object.sections[s];
        try symbols.append(arena, .{
            .name = name,
            .address = localAddress(loaded, @intCast(i)),
            .size = loaded.addresses[s] + section.size, // the end of the section, cut below
            .code = section.flags & (macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS) != 0,
        });
    }
    std.sort.pdq(debug.Symbol, symbols.items, {}, struct {
        fn lessThan(_: void, a: debug.Symbol, b: debug.Symbol) bool {
            return a.address < b.address;
        }
    }.lessThan);
    for (symbols.items, 0..) |*symbol, i| {
        const end = if (i + 1 < symbols.items.len) @min(symbol.size, symbols.items[i + 1].address) else symbol.size;
        symbol.size = end -| symbol.address;
    }
    return symbols.items;
}

/// The run address of a symbol defined in `loaded` (0 for one in a section that is not loaded).
fn localAddress(loaded: Loaded, index: u32) u64 {
    const symbol = loaded.object.symbols[index];
    if (symbol.n_type.bits.type == .abs) return symbol.n_value;
    if (symbol.n_sect == 0 or symbol.n_sect > loaded.addresses.len) return 0;
    const s = symbol.n_sect - 1;
    const base = loaded.addresses[s];
    if (base == 0) return 0;
    return base +% (symbol.n_value -% loaded.object.sections[s].addr);
}

/// Whether a symbol's address is one in the image: not absolute, and in a section that is loaded.
pub fn isInside(loaded: Loaded, index: u32) bool {
    return loaded.object.symbols[index].n_type.bits.type != .abs and localAddress(loaded, index) != 0;
}

/// The highest relocation type of arm64 Mach-O the runner applies (`ARM64_RELOC_ADDEND`); 11 is arm64e's.
const max_reloc_type = @backingInt(Arm64.ARM64_RELOC_ADDEND);

pub fn isCode(group: Group) bool {
    return group == .text or group == .rodata or group == .eh_frame;
}

pub fn sectionAlignment(section: macho.section_64) u64 {
    return @as(u64, 1) << @intCast(@min(section.@"align", 14));
}

/// `adrp x16, slot@page; ldr x16, [x16, slot@pageoff]; br x16`.
fn writeStub(at: u64, slot: u64) void {
    const code: *[3]u32 = @ptrFromInt(at);
    const pages: u32 = @bitCast(@as(i32, @intCast(@as(i64, @bitCast(slot >> 12)) - @as(i64, @bitCast(at >> 12)))));
    code[0] = 0x9000_0010 | ((pages & 3) << 29) | (((pages >> 2) & 0x7ffff) << 5);
    code[1] = 0xf940_0210 | (@as(u32, @intCast((slot & 0xfff) >> 3)) << 10);
    code[2] = 0xd61f_0200;
}

fn readField(l: *Linker, name: []const u8, field: []const u8) Error!u64 {
    return switch (field.len) {
        8 => std.mem.readInt(u64, field[0..8], .little),
        4 => std.mem.readInt(u32, field[0..4], .little),
        else => l.fail("{s}: a pointer relocation of {d} bytes", .{ name, field.len }),
    };
}

fn writeField(l: *Linker, name: []const u8, field: []u8, value: u64) Error!void {
    switch (field.len) {
        8 => std.mem.writeInt(u64, field[0..8], value, .little),
        4 => {
            // Signed or unsigned 32 bits: both are written.
            const signed: i64 = @bitCast(value);
            if (value > std.math.maxInt(u32) and (signed < std.math.minInt(i32) or signed > std.math.maxInt(i32)))
                return l.fail("{s}: a 32-bit relocation of a value {x} that does not fit", .{ name, value });
            std.mem.writeInt(u32, field[0..4], @truncate(value), .little);
        },
        else => return l.fail("{s}: a pointer relocation of {d} bytes", .{ name, field.len }),
    }
}

/// A `b` or `bl` that branches `delta` bytes.
pub fn branchTo(inst: u32, delta: i64) u32 {
    return (inst & 0xfc00_0000) | (@as(u32, @bitCast(@as(i32, @intCast(delta >> 2)))) & 0x03ff_ffff);
}

/// An `adrp` of the page `pages` away.
pub fn pageTo(inst: u32, pages: i64) u32 {
    const imm: u32 = @bitCast(@as(i32, @intCast(pages)));
    return (inst & 0x9f00_001f) | ((imm & 3) << 29) | (((imm >> 2) & 0x7ffff) << 5);
}

/// `add` (immediate), 32 or 64 bits, flags or not.
fn isAddImmediate(inst: u32) bool {
    return inst & 0x1f00_0000 == 0x1100_0000;
}

/// An `add` or a load or store (unsigned immediate) with `offset` (the low 12 bits of an address) put in its
/// immediate, scaled by the access size; null if the offset is not a multiple of it.
pub fn patchPageOffset(inst: u32, offset: u64) ?u32 {
    if (isAddImmediate(inst)) return (inst & ~@as(u32, 0x003f_fc00)) | (@as(u32, @intCast(offset)) << 10);
    if (inst & 0x3b00_0000 != 0x3900_0000) return null;
    var scale: u5 = @intCast(inst >> 30);
    // A 128-bit vector register: `size` 0, `opc` bit 1 set.
    if (inst & 0x0400_0000 != 0 and inst & 0x0080_0000 != 0 and scale == 0) scale = 4;
    if (offset & ((@as(u64, 1) << scale) - 1) != 0) return null;
    return (inst & ~@as(u32, 0x003f_fc00)) | (@as(u32, @intCast(offset >> scale)) << 10);
}

test "page offsets: add, scaled loads and stores, 128-bit vector loads" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, 0x9100_0000 | (0x123 << 10)), patchPageOffset(0x9100_0000, 0x123)); // add x0, x0
    try t.expectEqual(@as(?u32, 0xf940_0000 | (0x10 << 10)), patchPageOffset(0xf940_0000, 0x80)); // ldr x0, [x0]
    try t.expectEqual(@as(?u32, null), patchPageOffset(0xf940_0000, 0x84));
    try t.expectEqual(@as(?u32, 0xb900_0000 | (0x21 << 10)), patchPageOffset(0xb900_0000, 0x84)); // str w0, [x0]
    try t.expectEqual(@as(?u32, 0x3dc0_0000 | (0x2 << 10)), patchPageOffset(0x3dc0_0000, 0x20)); // ldr q0, [x0]
    try t.expectEqual(@as(?u32, 0x3940_0000 | (0x7ff << 10)), patchPageOffset(0x3940_0000, 0x7ff)); // ldrb w0, [x0]
    try t.expectEqual(@as(?u32, null), patchPageOffset(0x1400_0000, 0)); // b
}

test "stubs: adrp, ldr and br reach their GOT entry" {
    var code: [3]u32 align(4096) = undefined;
    const at = @intFromPtr(&code);
    const slot = (at & ~@as(u64, 0xfff)) + 3 * 4096 + 0x18;
    writeStub(at, slot);
    try std.testing.expectEqual(@as(u32, 0xd61f_0200), code[2]);
    try std.testing.expectEqual(@as(u32, 0xf940_0210 | (3 << 10)), code[1]);
    // adrp x16, +3 pages: immlo = 3, immhi = 0.
    try std.testing.expectEqual(@as(u32, 0x9000_0010 | (3 << 29)), code[0]);
}

test {
    _ = reader;
    _ = debug;
    _ = tls;
    _ = unwind;
    _ = @import("image.zig");
}

test "objects written by zjit: calls, stubs, GOT and page loads, data pointers, thread-locals" {
    if (comptime !tls.native) return error.SkipZigTest;
    const object = pjit.object;
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `main` calls into the other object (BRANCH26), into libc through a stub, reads a global through the GOT, a
    // pointer table through page loads and a thread-local through its descriptor.
    const main_src =
        \\func main 2
        \\e:
        \\  v2 = call @helper v0
        \\  v3 = const -5
        \\  v4 = call @labs v3
        \\  v5 = add v2 v4
        \\  v6 = addr @counter 0
        \\  v7 = load v6 0
        \\  v8 = add v5 v7
        \\  v9 = addr.direct @table 8
        \\  v10 = load v9 0
        \\  v11 = load v10 0
        \\  v12 = add v8 v11
        \\  v13 = tlsaddr @tv
        \\  v14 = load v13 0
        \\  v15 = add v12 v14
        \\  ret v15
        \\
    ;
    var a = object.Module.init(arena, .{ .format = .macho, .arch = .aarch64 });
    var main_func = try pjit.ir.parse(arena, main_src);
    try a.addFunc(arena, &main_func, try a.symbol("main"), .global);
    const a_bytes = try a.write(arena);

    var b = object.Module.init(arena, .{ .format = .macho, .arch = .aarch64 });
    var helper = try pjit.ir.parse(arena, "func helper 1\ne:\n  v1 = add v0 v0\n  ret v1\n");
    try b.addFunc(arena, &helper, try b.symbol("helper"), .global);
    const counter = try b.symbol("counter");
    try b.addData(counter, .global, .data, &std.mem.toBytes(@as(u64, 40)), 8, &.{});
    const table = try b.symbol("table");
    // Two pointers (UNSIGNED): the second, to `counter` + 0, is the one `main` reads.
    try b.addData(table, .global, .relro, &@as([16]u8, @splat(0)), 8, &.{ .{ .at = 0, .sym = try b.symbol("helper") }, .{ .at = 8, .sym = counter } });
    try b.addTls(try b.symbol("tv"), .global, &std.mem.toBytes(@as(u64, 1000)), 8, &.{});
    const b_bytes = try b.write(arena);

    var linker: Linker = .{ .gpa = arena };
    errdefer std.debug.print("{s}", .{linker.messages.items});
    try linker.addObject("a.o", a_bytes);
    try linker.addObject("b.o", b_bytes);
    try linker.resolveArchives(arena);
    try linker.resolveDynamic();
    const program = try linker.finish(arena);

    const argv = [_:null]?[*:0]const u8{null};
    // 2 * 7 + |-5| + 40 + 40 + 1000.
    try t.expectEqual(@as(c_int, 1099), program.main(7, &argv));
    const helper_address = linker.globals.items[linker.by_name.get("_helper").?].address;
    const pointers: *const [2]u64 = @ptrFromInt(linker.globals.items[linker.by_name.get("_table").?].address);
    try t.expectEqual(helper_address, pointers[0]);

    // Each thread starts from the template.
    const Thread = struct {
        fn run(main: @TypeOf(program.main), out: *c_int) void {
            out.* = main(1, &argv);
        }
    };
    var result: c_int = 0;
    (try std.Thread.spawn(.{}, Thread.run, .{ program.main, &result })).join();
    try t.expectEqual(@as(c_int, 1087), result);
}

/// What one link of `inputs` on `threads` threads gives: the objects it loaded in their order, its code and its
/// messages. The code is position-independent, so two links of the same inputs give the same bytes.
const Outcome = struct { objects: []const u8, code: []const u8, messages: []const u8, result: ?c_int };

fn linkOn(arena: std.mem.Allocator, inputs: []const Input, threads: usize) !Outcome {
    var linker: Linker = .{ .gpa = arena, .threads = threads };
    const program: ?Program = linked: {
        linker.addInputs(inputs) catch break :linked null;
        linker.resolveArchives(arena) catch break :linked null;
        linker.resolveDynamic() catch break :linked null;
        break :linked linker.finish(arena) catch null;
    };
    var objects: std.ArrayList(u8) = .empty;
    for (linker.objects.items) |loaded| try objects.print(arena, "{s}\n", .{loaded.object.name});
    const argv = [_:null]?[*:0]const u8{null};
    return .{
        .objects = objects.items,
        .code = if (program) |done| try arena.dupe(u8, done.image.code()) else "",
        .messages = linker.messages.items,
        .result = if (program) |done| done.main(1, &argv) else null,
    };
}

/// An object that defines `name` as the IR function `body`.
fn testObject(arena: std.mem.Allocator, name: []const u8, body: []const u8) ![]u8 {
    var module = pjit.object.Module.init(arena, .{ .format = .macho, .arch = .aarch64 });
    var func = try pjit.ir.parse(arena, body);
    try module.addFunc(arena, &func, try module.symbol(name), .global);
    return arena.dupe(u8, try module.write(arena));
}

/// Moves the first relocation of `bytes` past its section.
fn breakRelocation(bytes: []u8) !void {
    const object = try Object.parse("", bytes);
    for (object.sections) |section| {
        if (section.nreloc == 0) continue;
        std.mem.writeInt(i32, bytes[section.reloff..][0..4], 1 << 20, .little);
        return;
    }
    return error.TestUnexpectedResult;
}

test "the link does not depend on its thread count: load order, code and the first error" {
    if (comptime !tls.native) return error.SkipZigTest;
    const t = std.testing;
    const io = t.io;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const Files = struct {
        fn put(dir: std.Io.Dir, at: []const u8, a: std.mem.Allocator, kind: @FieldType(Input, "kind"), name: []const u8, bytes: []const u8) !Input {
            try dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
            return .{ .kind = kind, .path = try std.fs.path.join(a, &.{ at, name }) };
        }
    };

    // `main` calls the first of a chain of functions, one to an archive member, more than a thread's batch of them;
    // the last calls `which`, which both archives define.
    const links = 300;
    const main_bytes = try testObject(arena, "main", "func main 2\ne:\n  v2 = call @f0 v0\n  ret v2\n");
    const main_object = try Files.put(tmp.dir, root, arena, .object, "main.o", main_bytes);
    var first: std.ArrayList(u8) = .empty;
    try first.appendSlice(arena, reader.ar_magic);
    for (0..links) |n| {
        const callee = if (n + 1 == links) "which" else try std.fmt.allocPrint(arena, "f{d}", .{n + 1});
        const name = try std.fmt.allocPrint(arena, "f{d}", .{n});
        const body = try std.fmt.allocPrint(arena, "func {s} 1\ne:\n  v1 = call @{s} v0\n  v2 = add v1 v0\n  ret v2\n", .{ name, callee });
        try reader.appendMember(arena, &first, try std.fmt.allocPrint(arena, "{s}.o", .{name}), try testObject(arena, name, body));
    }
    // No one needs this member: that its names do not end must not matter.
    const unused = try testObject(arena, "unused", "func unused 1\ne:\n  ret v0\n");
    const strings = (try Object.parse("", unused)).strings;
    unused[@intFromPtr(strings.ptr) - @intFromPtr(unused.ptr) + strings.len - 1] = 'x';
    try t.expectError(error.BadObject, Object.parse("", unused));
    try reader.appendMember(arena, &first, "unused.o", unused);
    var second = try first.clone(arena);
    second.shrinkRetainingCapacity(reader.ar_magic.len);
    const which = "func which 1\ne:\n  v1 = const {d}\n  ret v1\n";
    try reader.appendMember(arena, &first, "which.o", try testObject(arena, "which", try std.fmt.allocPrint(arena, which, .{1000})));
    try reader.appendMember(arena, &second, "which.o", try testObject(arena, "which", try std.fmt.allocPrint(arena, which, .{2000})));
    const first_archive = try Files.put(tmp.dir, root, arena, .archive, "first.a", first.items);
    const second_archive = try Files.put(tmp.dir, root, arena, .archive, "second.a", second.items);

    // Two objects whose relocations cannot be applied, with many between them: the first is the one reported.
    var broken = try first.clone(arena);
    broken.shrinkRetainingCapacity(reader.ar_magic.len);
    for (0..links) |n| {
        const callee = if (n + 1 == links) "labs" else try std.fmt.allocPrint(arena, "f{d}", .{n + 1});
        const name = try std.fmt.allocPrint(arena, "f{d}", .{n});
        const bytes = try testObject(arena, name, try std.fmt.allocPrint(arena, "func {s} 1\ne:\n  v1 = call @{s} v0\n  ret v1\n", .{ name, callee }));
        if (n == 100 or n == 290) try breakRelocation(bytes);
        try reader.appendMember(arena, &broken, try std.fmt.allocPrint(arena, "{s}.o", .{name}), bytes);
    }
    const broken_archive = try Files.put(tmp.dir, root, arena, .archive, "broken.a", broken.items);
    const damaged = try Files.put(tmp.dir, root, arena, .object, "damaged.o", "not an object");
    const no_archive = try Files.put(tmp.dir, root, arena, .archive, "damaged.a", "not an archive");
    const missing: Input = .{ .kind = .object, .path = "/nonexistent/missing.o" };

    const cases = [_]struct { inputs: []const Input, result: ?c_int, message: []const u8 }{
        .{ .inputs = &.{ main_object, first_archive, second_archive }, .result = 1000 + links, .message = "" },
        .{ .inputs = &.{ second_archive, main_object, first_archive }, .result = 2000 + links, .message = "" },
        .{ .inputs = &.{ main_object, broken_archive }, .result = null, .message = "broken.a(f100.o): a relocation at 1048576, past its section\n" },
        .{ .inputs = &.{ main_object, missing, damaged }, .result = null, .message = "cannot read `/nonexistent/missing.o`\n" },
        .{ .inputs = &.{ main_object, damaged, missing }, .result = null, .message = "damaged.o: not a Mach-O arm64 object, or a damaged one\n" },
        .{ .inputs = &.{ no_archive, main_object, damaged }, .result = null, .message = "damaged.a: not an archive\n" },
        .{ .inputs = &.{ main_object, main_object, first_archive }, .result = null, .message = "main.o\n" },
        .{ .inputs = &.{main_object}, .result = null, .message = "undefined symbol `_f0`\n" },
    };
    for (cases) |case| {
        const serial = try linkOn(arena, case.inputs, 1);
        try t.expectEqual(case.result, serial.result);
        try t.expect(std.mem.endsWith(u8, serial.messages, case.message));
        for ([_]usize{ 2, 3, 8, 64 }) |threads| {
            const outcome = try linkOn(arena, case.inputs, threads);
            try t.expectEqual(serial.result, outcome.result);
            try t.expectEqualStrings(serial.messages, outcome.messages);
            try t.expectEqualStrings(serial.objects, outcome.objects);
            try t.expectEqualSlices(u8, serial.code, outcome.code);
        }
    }
}

test "malformed relocations and local symbols return LinkFailed or 0 instead of panicking" {
    const t = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var linker: Linker = .{ .gpa = arena };
    var bad_sym = std.mem.zeroes(macho.nlist_64);
    bad_sym.n_type = @bitCast(@as(u8, 0x0e)); // N_SECT, local (not external)
    bad_sym.n_sect = 0; // invalid section ordinal 0
    var bad_sym2 = bad_sym;
    bad_sym2.n_sect = 5; // past sections.len

    var text_sect = std.mem.zeroes(macho.section_64);
    @memcpy(text_sect.sectname[0..6], "__text");
    @memcpy(text_sect.segname[0..6], "__TEXT");
    text_sect.size = 4;
    text_sect.flags = macho.S_ATTR_PURE_INSTRUCTIONS;

    // 1. localAddress must not underflow/panic on n_sect == 0 or n_sect > sections.len.
    const syms = [_]macho.nlist_64{ bad_sym, bad_sym2 };
    const sects = [_]macho.section_64{text_sect};
    var globals_map = [_]u32{ none, none };
    var addrs = [_]u64{0x1000};
    const loaded_local: Loaded = .{
        .object = .{
            .name = "bad.o",
            .bytes = &.{},
            .sections = &sects,
            .symbols = &syms,
            .strings = &.{},
            .indirect = &.{},
        },
        .addresses = &addrs,
        .origin = .{},
        .globals = &globals_map,
    };
    try t.expectEqual(@as(u64, 0), localAddress(loaded_local, 0));
    try t.expectEqual(@as(u64, 0), localAddress(loaded_local, 1));
    // Nor may the list for debuggers, which has no entry for either.
    try t.expectEqual(@as(usize, 0), (try debugSymbols(arena, loaded_local)).len);

    // 2. gotEntry must return LinkFailed on out-of-range r_symbolnum instead of panicking.
    const bad_got_reloc: Reloc = .{
        .r_address = 0,
        .r_symbolnum = 99,
        .r_pcrel = 1,
        .r_length = 2,
        .r_extern = 1,
        .r_type = @backingInt(Arm64.ARM64_RELOC_GOT_LOAD_PAGE21),
    };
    try t.expectError(error.LinkFailed, linker.gotEntry(loaded_local, bad_got_reloc, .{ .got = 0x2000, .stubs = 0x3000 }));

    // 3. PAGE21 and PAGEOFF12 with r_length != 2 (width != 4) must return LinkFailed instead of panicking.
    const narrow_relocs = [_]Reloc{
        .{
            .r_address = 0,
            .r_symbolnum = 0,
            .r_pcrel = 1,
            .r_length = 0, // width = 1 byte
            .r_extern = 1,
            .r_type = @backingInt(Arm64.ARM64_RELOC_PAGE21),
        },
        .{
            .r_address = 0,
            .r_symbolnum = 0,
            .r_pcrel = 0,
            .r_length = 1, // width = 2 bytes
            .r_extern = 1,
            .r_type = @backingInt(Arm64.ARM64_RELOC_PAGEOFF12),
        },
    };
    for (narrow_relocs) |r| {
        const reloc_bytes = std.mem.asBytes(&r);
        var sect = text_sect;
        sect.reloff = 0;
        sect.nreloc = 1;
        const one_sect = [_]macho.section_64{sect};
        const loaded_reloc: Loaded = .{
            .object = .{
                .name = "narrow.o",
                .bytes = reloc_bytes,
                .sections = &one_sect,
                .symbols = &syms,
                .strings = &.{},
                .indirect = &.{},
            },
            .addresses = &addrs,
            .origin = .{},
            .globals = &globals_map,
        };
        var buf = [_]u8{ 0, 0, 0, 0 };
        try t.expectError(error.LinkFailed, linker.relocateAs(loaded_reloc, 0, &buf, 0x1000, .{ .got = 0x2000, .stubs = 0x3000 }, false));
    }
}
