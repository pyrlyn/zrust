//! A program's linked image, kept between its runs (docs/ZJIT.md "The stored image"). Linking a large program again at
//! every start gives the same image every time: this writes the image down once it is linked, starts the next run from
//! it, and after an edit links only the inputs that changed, into the room left behind the code and the data.
//!
//! There are two files. `image` is the first link: its code and data, with an offset from the image's start wherever
//! they hold an address in themselves, and tables that describe them. It stays as it is until the program is linked in
//! full again, so its pages stay in the system's cache. `patch` is what the edits since then put on top, written anew
//! by each: the code and data linked since, what they replace in the image, and tables of the same kind.
//!
//! What is read of them is hashed first, and an offset or a count from them is still checked before it is used. A file that is
//! anything else than expected is ignored, and the program linked in full.
//!
//! A patched image has to behave as a link of all inputs would. What a link resolves by the order of its inputs, or
//! by a file the patch does not read, is refused, and the program is linked in full.

const std = @import("std");
const macho = std.macho;
const pjit = @import("pyrlyn_jit");
const link = @import("link.zig");
const reader = @import("macho.zig");
const tls = @import("tls.zig");
const unwind = @import("unwind.zig");

const c = struct {
    extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
    extern "c" fn close(fd: c_int) c_int;
    extern "c" fn pwrite(fd: c_int, buf: [*]const u8, len: usize, at: i64) isize;
    extern "c" fn ftruncate(fd: c_int, len: i64) c_int;
    extern "c" fn flock(fd: c_int, operation: c_int) c_int;
    extern "c" fn rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn sysctlbyname(name: [*:0]const u8, old: ?*anyopaque, old_len: ?*usize, new: ?*const anyopaque, new_len: usize) c_int;
    const O_RDONLY = 0x0;
    const O_WRONLY = 0x1;
    const O_CREAT = 0x200;
    const O_EXCL = 0x800;
    const O_CLOEXEC = 0x1000000;
    const LOCK_EX = 0x2;
    const LOCK_NB = 0x4;
};

const page = pjit.JitImage.page;
/// A run that links in full leaves this instead of an image: many programs, tests among them, run once per build.
const marker = "a run of zrust-jit\n";
/// The least image worth its place on disk: a smaller program links in a few tens of milliseconds.
const least_size = 32 << 20;

pub const Options = struct {
    off: bool = false,
    /// Stores at the first run, whatever the size: for tests.
    always: bool = false,
    /// Says on stderr what became of the image, and why.
    explain: bool = false,

    /// `ZRUST_JIT_IMAGE`: words separated by commas.
    pub fn parse(text: []const u8) Options {
        var options: Options = .{};
        var words = std.mem.tokenizeAny(u8, text, ", ");
        while (words.next()) |word| {
            inline for (@typeInfo(Options).@"struct".field_names) |name| {
                if (std.mem.eql(u8, word, name)) @field(options, name) = true;
            }
        }
        return options;
    }
};

// ---- The file ---------------------------------------------------------------------------------------------------

/// The last byte is the format's version.
const magic: [8]u8 = "zrjtimg\x02".*;

/// Offsets in the image are from its start, so it is under 4 GiB.
const Header = extern struct {
    magic: [8]u8 = magic,
    /// Of the rest of the header.
    check: u64 = 0,
    /// Of the tables a start reads, and of those only a patch does.
    hashes: [2]u64 = @splat(0),
    len: u64 = 0,
    /// The `check` of the image a patch is of; 0 for an image.
    of: u64 = 0,
    manifest: u64,
    runner: u64,
    /// A file that was being written when the machine went down may hold anything.
    boot: u64,
    code_size: u64,
    data_size: u64,
    /// The thread-local template: where it starts, where its zeroes start and end, and its alignment.
    template: [4]u64,
    tables: Directory = undefined,

    fn checked(h: Header) u64 {
        var plain = h;
        plain.check = 0;
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&plain));
    }
};
const Directory = [@typeInfo(Tables).@"struct".field_names.len]extern struct { at: u64, count: u64 };
comptime {
    std.debug.assert(@sizeOf(Header) <= page);
}

const Tables = struct {
    inputs: []const Input = &.{},
    batches: []const Batch = &.{},
    slots: []const Slot = &.{},
    initializers: []const Initializer = &.{},
    names: []const Name = &.{},
    uses: []const Use = &.{},
    elsewhere: []const Elsewhere = &.{},
    /// Where the image holds an address in itself.
    pointers: []const u32 = &.{},
    externals: []const External = &.{},
    bounds: []const Bound = &.{},
    descriptors: []const Descriptor = &.{},
    strings: []const u8 = &.{},
    unwind: []const u8 = &.{},
    /// What a patch changes in the code and data below it.
    edits: []const Edit = &.{},

    /// By far the largest, for what a start without an edit has no use for.
    fn isForPatch(comptime name: []const u8) bool {
        return @FieldType(Tables, name) == []const Name or @FieldType(Tables, name) == []const Use or @FieldType(Tables, name) == []const Elsewhere;
    }

    fn hashed(tables: Tables, threads: usize, comptime for_patch: bool) u64 {
        var hash: u64 = 0;
        inline for (@typeInfo(Tables).@"struct".field_names) |name| {
            if (comptime isForPatch(name) == for_patch) hash = hash *% 31 +% hashOf(threads, std.mem.sliceAsBytes(@field(tables, name)));
        }
        return hash;
    }
};

const Input = extern struct {
    identity: link.Identity,
    contents: u64,
    /// The batch its objects are in; 0 is the first link.
    batch: u32,
    _: u32 = 0,
};
/// What one link put into the image.
const Batch = extern struct {
    /// Of its code and of its data in the file.
    hashes: [2]u64 = @splat(0),
    id: u32,
    code: Part,
    data: Part,
    /// `data` that is not zero, from its start.
    filled: u32,
    eh_frame: Part,
    /// In `Tables.unwind` of the file the batch is in.
    unwind: Part,
    /// Where the file has its code; the data follows.
    stored: u32 = 0,
    _: u32 = 0,
};
const Part = extern struct {
    at: u32 = 0,
    len: u32 = 0,

    fn end(p: Part) u64 {
        return @as(u64, p.at) + p.len;
    }
    fn holds(p: Part, at: u32) bool {
        return at >= p.at and at < p.end();
    }
};
/// Where a section of thread-locals is in the template.
const Slot = extern struct {
    input: u32,
    part: Part,
    zero: u32,
};
/// A pointer to a static constructor.
const Initializer = extern struct { at: u32, input: u32 };
/// What the image knows about a name, by its hash, in the order of the hashes.
const Name = extern struct {
    hash: u64,
    at: u32,
    /// The input that defines it, or one of the `Owner`s.
    input: u32,
    /// Its uses: `count` of them from `uses`.
    uses: u32 = 0,
    count: packed struct(u32) { n: u31 = 0, weak: bool = false } = .{},
};
const Owner = struct {
    /// Common symbols, which the linker allocates.
    const linker = link.no_input;
    /// A dynamic library or the runner.
    const outside = link.no_input - 1;
    /// None in this set of tables, which only has uses of it.
    const unknown = link.no_input - 2;

    fn isInput(owner: u32) bool {
        return owner < unknown;
    }
};
/// `Name.at` of a name that is not an address in the image.
const no_place = std.math.maxInt(u32);
const Use = extern struct { at: u32, input: u32, addend: i32, how: u32 };
/// An input that defines a name the image does not have from it.
const Elsewhere = extern struct { hash: u64, input: u32, _: u32 = 0 };
/// `weak`: no library has it, and the program can do without.
const External = extern struct { at: u32, len: u32, weak: u32 };
const Bound = extern struct { at: u32, external: u32, addend: i64 };
const Descriptor = extern struct { at: u32, offset: u32 };
/// The first `len` of `bytes` go to `at`; if `is_address`, all 8 are an offset from the image's start.
const Edit = extern struct { at: u32, len: u16, is_address: u16 = 0, bytes: [8]u8 };

/// Checks where the tables are and that they are in the file.
fn decode(bytes: []const u8, directory: *const Directory) ?Tables {
    var tables: Tables = .{};
    inline for (@typeInfo(Tables).@"struct".field_names, 0..) |name, n| {
        const Element = std.meta.Child(@FieldType(Tables, name));
        const at = directory[n].at;
        const len = std.math.mul(u64, directory[n].count, @sizeOf(Element)) catch return null;
        const end = std.math.add(u64, at, len) catch return null;
        if (end > bytes.len or at % 8 != 0) return null;
        const items: [*]const Element = @ptrCast(@alignCast(bytes.ptr + @as(usize, @intCast(at))));
        @field(tables, name) = items[0..@intCast(directory[n].count)];
    }
    return tables;
}

/// Writes the tables from `start` on and returns where they end.
fn encode(out: *Output, start: u64, tables: Tables, directory: *Directory) u64 {
    var at = start;
    inline for (@typeInfo(Tables).@"struct".field_names, 0..) |name, n| {
        const items = @field(tables, name);
        directory[n] = .{ .at = at, .count = items.len };
        out.put(at, std.mem.sliceAsBytes(items));
        at = std.mem.alignForward(u64, at + std.mem.sliceAsBytes(items).len, 8);
    }
    return at;
}

/// A new file; what fails to be written is found at the end.
const Output = struct {
    fd: c_int,
    failed: std.atomic.Value(bool) = .init(false),

    fn put(out: *Output, at: u64, bytes: []const u8) void {
        var done: usize = 0;
        while (done < bytes.len) {
            const n = c.pwrite(out.fd, bytes.ptr + done, bytes.len - done, @intCast(at + done));
            if (n <= 0) {
                out.failed.store(true, .monotonic);
                return;
            }
            done += @intCast(n);
        }
    }
};

/// The size of the pieces several threads hash or copy.
const chunk = 1 << 20;

/// Wyhash: 30 GB/s on an M4 where the standard library's XxHash3 does 1.2, and an image is a hundred megabytes.
fn hashOf(threads: usize, bytes: []const u8) u64 {
    const Context = struct { bytes: []const u8, sum: *std.atomic.Value(u64) };
    var sum: std.atomic.Value(u64) = .init(bytes.len);
    _ = link.parallel(threads, (bytes.len + chunk - 1) / chunk, 1, Context{ .bytes = bytes, .sum = &sum }, struct {
        fn work(x: Context, n: usize) bool {
            _ = x.sum.fetchAdd(hashOfChunk(x.bytes, n), .monotonic);
            return true;
        }
    }.work);
    return sum.load(.monotonic);
}

fn hashOfChunk(bytes: []const u8, n: usize) u64 {
    return std.hash.Wyhash.hash(n, bytes[n * chunk .. @min((n + 1) * chunk, bytes.len)]);
}

/// The static constructors of the objects, in the order a link runs them, which is not that of the sections in the
/// image: those of each input in a list of its own if there is one for each, else all in one.
fn initializersOf(arena: std.mem.Allocator, l: *const link.Linker, base: u64, input_of: []const u32, lists: []std.ArrayList(Initializer)) !void {
    for (l.objects.items) |loaded| for (loaded.object.sections, loaded.addresses) |section, address| {
        if (reader.sectionType(section) != macho.S_MOD_INIT_FUNC_POINTERS or address == 0) continue;
        const list = &lists[if (lists.len == 1) 0 else loaded.origin.input];
        for (0..@intCast(section.size / 8)) |n| try list.append(arena, .{ .at = @intCast(address - base + n * 8), .input = input_of[loaded.origin.input] });
    };
}

/// The entry of `hash` in a table in the order of its hashes. They are spread evenly, so a guess lands close.
fn find(comptime T: type, table: []const T, hash: u64) ?usize {
    var low: usize = 0;
    var high = table.len;
    while (low < high) {
        const from = table[low].hash;
        const to = table[high - 1].hash;
        if (hash < from or hash > to) return null;
        const guess = low + @as(usize, @intCast(@as(u128, hash - from) * (high - 1 - low) / (@as(u128, to - from) + 1)));
        const found = table[guess].hash;
        if (found == hash) {
            // The first of its equals.
            var at = guess;
            while (at > 0 and table[at - 1].hash == hash) at -= 1;
            return at;
        }
        if (found < hash) low = guess + 1 else high = guess;
    }
    return null;
}

fn byHash(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, a: T, b: T) bool {
            return a.hash < b.hash;
        }
    }.less;
}

// ---- Describing a link ------------------------------------------------------------------------------------------

/// A use, with its name as an index in a list of names not yet in order.
const Reference = struct { name: u32, use: Use };

/// What a link adds to the tables.
const Description = struct {
    names: std.ArrayList(Name) = .empty,
    references: std.ArrayList(Reference) = .empty,
    elsewhere: std.ArrayList(Elsewhere) = .empty,
    pointers: std.ArrayList(u32) = .empty,
    externals: std.ArrayList(External) = .empty,
    bounds: std.ArrayList(Bound) = .empty,
    descriptors: std.ArrayList(Descriptor) = .empty,
    strings: std.ArrayList(u8) = .empty,

    /// The names' indexes by hash, when what is added may name what is there already.
    known: ?std.AutoHashMapUnmanaged(u64, u32) = null,

    /// Adds a name, or what is new about one that is there. Returns its index.
    fn addName(d: *Description, arena: std.mem.Allocator, new: Name) !u32 {
        const index: u32 = @intCast(d.names.items.len);
        if (d.known) |*known| {
            const entry = try known.getOrPut(arena, new.hash);
            if (entry.found_existing) {
                const old = &d.names.items[entry.value_ptr.*];
                if (new.input != Owner.unknown) old.* = new;
                return entry.value_ptr.*;
            }
            entry.value_ptr.* = index;
        }
        try d.names.append(arena, new);
        return index;
    }

    fn addExternal(d: *Description, arena: std.mem.Allocator, of: []const u8, weak: bool) !u32 {
        try d.externals.append(arena, .{ .at = @intCast(d.strings.items.len), .len = @intCast(of.len), .weak = @intFromBool(weak) });
        try d.strings.appendSlice(arena, of);
        try d.strings.append(arena, 0);
        return @intCast(d.externals.items.len - 1);
    }

    /// Adds what `l` linked and `notes` says about it. `input_of` gives the program's inputs for the linker's.
    fn add(d: *Description, arena: std.mem.Allocator, l: *const link.Linker, notes: *const link.Notes, base: u64, input_of: []const u32) !void {
        const index_of = try arena.alloc(u32, l.globals.items.len);
        try d.names.ensureUnusedCapacity(arena, l.globals.items.len);
        for (l.globals.items, index_of) |g, *index| {
            var new: Name = .{ .hash = g.hash, .at = no_place, .input = Owner.unknown, .count = .{ .weak = g.weak } };
            switch (g.definition) {
                .object => |at| {
                    const by = l.objects.items[at.object];
                    new.input = input_of[by.origin.input];
                    if (link.isInside(by, at.symbol)) new.at = @intCast(g.address - base);
                },
                .common => {
                    new.input = Owner.linker;
                    new.at = @intCast(g.address - base);
                },
                .absolute => new.input = Owner.outside,
                .image, .undefined => {},
            }
            index.* = try d.addName(arena, new);
        }
        try d.references.ensureUnusedCapacity(arena, notes.uses.items.len);
        for (notes.uses.items) |use| {
            // Beyond what a use holds, it cannot be redone.
            const addend = std.math.cast(i32, use.addend);
            d.references.appendAssumeCapacity(.{ .name = index_of[use.global], .use = .{
                .at = @intCast(use.at - base),
                .input = if (use.input == link.no_input) link.no_input else input_of[use.input],
                .addend = addend orelse 0,
                .how = @backingInt(if (addend == null) link.Notes.How.fixed else use.how),
            } });
        }
        try d.pointers.ensureUnusedCapacity(arena, notes.pointers.items.len);
        for (notes.pointers.items) |pointer| d.pointers.appendAssumeCapacity(@intCast(pointer.at - base));
        const external_of = try arena.alloc(u32, l.globals.items.len);
        @memset(external_of, link.none);
        try d.bounds.ensureUnusedCapacity(arena, notes.bounds.items.len);
        for (notes.bounds.items) |bound| {
            const known = &external_of[bound.global];
            const g = l.globals.items[bound.global];
            if (known.* == link.none) known.* = try d.addExternal(arena, g.name, g.address == 0);
            d.bounds.appendAssumeCapacity(.{ .at = @intCast(bound.at - base), .external = known.*, .addend = bound.addend });
        }
        for (notes.descriptors.items) |descriptor| try d.descriptors.append(arena, .{ .at = @intCast(descriptor.at - base), .offset = @intCast(descriptor.offset) });
        try d.addElsewhere(arena, l, input_of);
    }

    /// The names in the archives' tables that the image does not have from there.
    fn addElsewhere(d: *Description, arena: std.mem.Allocator, l: *const link.Linker, input_of: []const u32) !void {
        const Context = struct { l: *const link.Linker, input_of: []const u32, out: []std.ArrayList(Elsewhere) };
        const out = try arena.alloc(std.ArrayList(Elsewhere), l.archives.items.len);
        @memset(out, .empty);
        const failed = link.parallel(l.threadCount(), out.len, 1, Context{ .l = l, .input_of = input_of, .out = out }, struct {
            fn work(x: Context, n: usize) bool {
                const archive = x.l.archives.items[n];
                for (archive.indexed, archive.indexed_hashes) |definition, hash| {
                    if (x.l.by_name.getAdapted(link.Name{ .name = definition.name.ptr[0..definition.name.len :0], .hash = hash }, link.Prehashed{})) |g| {
                        switch (x.l.globals.items[g].definition) {
                            .object => |by| {
                                const origin = x.l.objects.items[by.object].origin;
                                if (origin.input == archive.input and origin.member == definition.member) continue;
                            },
                            else => {},
                        }
                    }
                    x.out[n].append(std.heap.smp_allocator, .{ .hash = hash, .input = x.input_of[archive.input] }) catch return false;
                }
                return true;
            }
        }.work);
        if (failed != null) return error.OutOfMemory;
        for (out) |*list| {
            try d.elsewhere.appendSlice(arena, list.items);
            list.deinit(std.heap.smp_allocator);
        }
    }

    /// The tables, in their order. Null if two names have one hash.
    fn finish(d: *Description, arena: std.mem.Allocator) !?Tables {
        const names = d.names.items;
        for (d.references.items) |reference| names[reference.name].count.n += 1;
        const Keyed = struct { hash: u64, index: u32 };
        var order: std.ArrayList(Keyed) = try .initCapacity(arena, names.len);
        for (names, 0..) |name, n| {
            if (name.input != Owner.unknown or name.count.n > 0) order.appendAssumeCapacity(.{ .hash = name.hash, .index = @intCast(n) });
        }
        std.sort.pdq(Keyed, order.items, {}, byHash(Keyed));
        const sorted = try arena.alloc(Name, order.items.len);
        const next = try arena.alloc(u32, names.len);
        var total: u32 = 0;
        for (order.items, sorted, 0..) |key, *name, n| {
            if (n > 0 and order.items[n - 1].hash == key.hash) return null;
            name.* = names[key.index];
            name.uses = total;
            next[key.index] = total;
            total += name.count.n;
        }
        const uses = try arena.alloc(Use, total);
        for (d.references.items) |reference| {
            uses[next[reference.name]] = reference.use;
            next[reference.name] += 1;
        }
        std.sort.pdq(Elsewhere, d.elsewhere.items, {}, byHash(Elsewhere));
        return .{
            .names = sorted,
            .uses = uses,
            .elsewhere = d.elsewhere.items,
            .pointers = d.pointers.items,
            .externals = d.externals.items,
            .bounds = d.bounds.items,
            .descriptors = d.descriptors.items,
            .strings = d.strings.items,
        };
    }
};

/// Writes a batch into the file at `batch.stored`, as it is in memory but for what depends on this run, and hashes it.
fn writeBatch(s: *const Store, out: *Output, image: pjit.JitImage.Image, batch: *Batch, notes: *const link.Notes) !void {
    const base = @intFromPtr(image.mem.ptr);
    const Form = struct {
        batch: Batch,
        code: []u8,
        data: []u8,
        fn set(f: @This(), at: u64, bytes: []const u8) void {
            const in_code = at < f.batch.code.end() and at >= f.batch.code.at;
            const into = if (in_code) f.code else f.data;
            @memcpy(into[@intCast(at - (if (in_code) f.batch.code.at else f.batch.data.at))..][0..bytes.len], bytes);
        }
    };
    const whole = try s.arena.alloc(u8, @as(usize, batch.code.len) + batch.filled);
    const form: Form = .{ .batch = batch.*, .code = whole[0..batch.code.len], .data = whole[batch.code.len..] };
    @memcpy(form.code, image.mem[batch.code.at..][0..batch.code.len]);
    @memcpy(form.data, image.mem[batch.data.at..][0..batch.filled]);
    for (notes.pointers.items) |pointer| form.set(pointer.at - base, std.mem.asBytes(&(pointer.to -% base)));
    for (notes.bounds.items) |bound| form.set(bound.at - base, &@as([8]u8, @splat(0)));
    for (notes.descriptors.items) |descriptor| form.set(descriptor.at - base, &@as([@sizeOf(tls.Descriptor)]u8, @splat(0)));
    batch.hashes = .{ hashOf(s.threadCount(), form.code), hashOf(s.threadCount(), form.data) };
    out.put(batch.stored, whole);
}

// ---- The store --------------------------------------------------------------------------------------------------

/// A program ready to start.
pub const Start = struct {
    main: @FieldType(link.Program, "main"),
    initializers: []const link.Initializer,
};

const Refused = error{ Refused, OutOfMemory };

pub const Store = struct {
    arena: std.mem.Allocator,
    options: Options,
    image_path: [:0]const u8,
    patch_path: [:0]const u8,
    fresh_paths: [2][:0]const u8,
    /// Where the files are.
    dir: [:0]const u8,
    manifest: u64,
    runner: u64,
    boot: u64,
    inputs: []const link.Input,
    threads: ?usize = null,
    /// The image as this run found it: absent, a marker, or an image.
    found: ?[]const u8 = null,
    found_as: link.Identity = .{},
    /// Why the program is not started from the image.
    reason: []const u8 = "",
    notes: link.Notes = .{},

    /// `runner` is the path of the running executable: another one may lay an image out in another way.
    pub fn open(arena: std.mem.Allocator, options: Options, manifest_path: []const u8, manifest: []const u8, runner: [:0]const u8, inputs: []const link.Input) !Store {
        const dir = try dirOf(arena, std.fs.path.dirname(manifest_path) orelse ".");
        var s: Store = .{
            .arena = arena,
            .options = options,
            .image_path = try std.fs.path.joinZ(arena, &.{ dir, "image" }),
            .patch_path = try std.fs.path.joinZ(arena, &.{ dir, "patch" }),
            .fresh_paths = .{ try std.fs.path.joinZ(arena, &.{ dir, "image.new" }), try std.fs.path.joinZ(arena, &.{ dir, "patch.new" }) },
            .dir = dir,
            .manifest = std.hash.Wyhash.hash(0, manifest),
            .runner = 0,
            .boot = 0,
            .inputs = inputs,
        };
        if (statOf(runner)) |identity| s.runner = std.hash.Wyhash.hash(0, std.mem.asBytes(&identity));
        var uuid: [64]u8 = undefined;
        var len: usize = uuid.len;
        if (c.sysctlbyname("kern.bootsessionuuid", &uuid, &len, null, 0) == 0) s.boot = std.hash.Wyhash.hash(0, uuid[0..len]);
        if (link.mapFile(s.image_path)) |seen| {
            s.found = seen.bytes;
            s.found_as = seen.identity;
        }
        return s;
    }

    /// Where a program's image is kept, given the directory of its manifest. Cargo empties a unit's `out` before each
    /// build of it, the edit's among them, but nothing beside it; and `cargo clean` removes the unit's directory whole.
    fn dirOf(arena: std.mem.Allocator, kept: []const u8) ![:0]const u8 {
        const own = try arena.dupeSentinel(u8, kept, 0);
        const out = std.fs.path.dirname(kept) orelse return own;
        const unit = std.fs.path.dirname(out) orelse return own;
        if (!std.mem.eql(u8, std.fs.path.basename(out), "out")) return own;
        if (statOf(try std.fs.path.join(arena, &.{ unit, "fingerprint" })) == null) return own;
        const dir = try std.fs.path.joinZ(arena, &.{ unit, std.fs.path.basename(kept) });
        _ = std.c.mkdir(dir, 0o755);
        return dir;
    }

    fn refuse(s: *Store, reason: []const u8) error{Refused} {
        s.reason = reason;
        return error.Refused;
    }

    fn explain(s: *const Store, comptime format: []const u8, args: anytype) void {
        if (s.options.explain) std.debug.print("zrust-jit: image: " ++ format ++ "\n", args);
    }

    fn threadCount(s: *const Store) usize {
        return s.threads orelse (std.Thread.getCpuCount() catch 1);
    }

    /// The program from its stored image, patched if inputs changed. Null if it has to be linked. `dylibs.wait()` is
    /// whether the program's dynamic libraries are loaded.
    pub fn start(s: *Store, dylibs: anytype) error{OutOfMemory}!?Start {
        return s.load(dylibs) catch |err| switch (err) {
            error.Refused => {
                s.explain("a full link: {s}", .{s.reason});
                return null;
            },
            error.OutOfMemory => |e| return e,
        };
    }

    /// What the full link that follows has to leave room for and write down, if its image is to be stored.
    pub fn keep(s: *Store) ?link.Keep {
        // Writing it costs more than a link, so only a second start in a row that has no use for what is there is
        // taken for a sign of more.
        if (!s.options.always and !s.isMarked()) return null;
        return .{ .notes = &s.notes, .least = if (s.options.always) 0 else least_size, .room = roomFor };
    }

    /// Stores a program linked in full, or leaves a marker for the next run to do it. Whatever goes wrong, the
    /// program runs.
    pub fn save(s: *Store, l: *const link.Linker, program: link.Program) void {
        const size = program.plan.code_len + program.plan.data_len;
        if (l.notes == null) {
            return if (size >= least_size) s.mark();
        }
        s.saveLinked(l, program) catch |err| {
            s.explain("not stored: {s}", .{if (err == error.Refused) s.reason else @errorName(err)});
            // The one there is of no use.
            s.mark();
        };
    }

    fn isMarked(s: *const Store) bool {
        return std.mem.eql(u8, s.found orelse return false, marker);
    }

    fn mark(s: *Store) void {
        const lock = s.takeLock() orelse return;
        defer _ = c.close(lock);
        _ = c.unlink(s.patch_path);
        var out = create(s.fresh(s.image_path)) orelse return;
        out.put(0, marker);
        _ = s.publish(&out, s.image_path);
    }

    /// The name a file has until it is whole.
    fn fresh(s: *const Store, path: [:0]const u8) [:0]const u8 {
        return if (path.ptr == s.image_path.ptr) s.fresh_paths[0] else s.fresh_paths[1];
    }

    /// One process writes at a time; the others run without. The directory is what every build of the program has in
    /// common: its manifest is another file after each.
    fn takeLock(s: *Store) ?c_int {
        const fd = c.open(s.dir, c.O_RDONLY | c.O_CLOEXEC);
        if (fd < 0) return null;
        if (c.flock(fd, c.LOCK_EX | c.LOCK_NB) == 0) return fd;
        _ = c.close(fd);
        return null;
    }

    fn create(path: [:0]const u8) ?Output {
        _ = c.unlink(path);
        const fd = c.open(path, c.O_WRONLY | c.O_CREAT | c.O_EXCL | c.O_CLOEXEC, @as(c_uint, 0o644));
        return if (fd < 0) null else .{ .fd = fd };
    }

    /// Puts the new file in place of the old, which a process that has it mapped keeps.
    fn publish(s: *Store, out: *Output, path: [:0]const u8) bool {
        const closed = c.close(out.fd) == 0;
        if (closed and !out.failed.load(.monotonic) and c.rename(s.fresh(path), path) == 0) return true;
        _ = c.unlink(s.fresh(path));
        return false;
    }

    /// Writes the tables from `start_of` on, then the header.
    fn close(s: *Store, out: *Output, header: Header, start_of: u64, tables: Tables) void {
        var h = header;
        h.manifest = s.manifest;
        h.runner = s.runner;
        h.boot = s.boot;
        h.len = encode(out, std.mem.alignForward(u64, start_of, 8), tables, &h.tables);
        // Empty tables at the end are inside the file too.
        if (c.ftruncate(out.fd, @intCast(h.len)) != 0) return out.failed.store(true, .monotonic);
        h.hashes = .{ tables.hashed(s.threadCount(), false), tables.hashed(s.threadCount(), true) };
        h.check = h.checked();
        out.put(0, std.mem.asBytes(&h));
    }

    /// Checks a file and finds its tables.
    fn read(s: *Store, bytes: []const u8) Refused!struct { *const Header, Tables } {
        const damaged = "the file is damaged";
        if (bytes.len < page) return s.refuse(damaged);
        const h: *const Header = @ptrCast(@alignCast(bytes.ptr));
        if (!std.mem.eql(u8, &h.magic, &magic) or h.check != h.checked()) return s.refuse(damaged);
        if (h.runner != s.runner) return s.refuse("another zrust-jit wrote it");
        if (h.boot != s.boot) return s.refuse("the machine was restarted");
        if (h.manifest != s.manifest) return s.refuse("the program has other inputs");
        if (h.len != bytes.len) return s.refuse(damaged);
        const tables = decode(bytes, &h.tables) orelse return s.refuse(damaged);
        if (tables.inputs.len != s.inputs.len or h.hashes[0] != tables.hashed(s.threadCount(), false)) return s.refuse(damaged);
        return .{ h, tables };
    }

    fn saveLinked(s: *Store, l: *const link.Linker, program: link.Program) !void {
        const image = program.image;
        const p = program.plan;
        if (s.notes.refusal) |reason| return s.refuse(reason);
        if (image.mem.len > std.math.maxInt(u32) - page) return s.refuse("the program is over 4 GiB");
        const lock = s.takeLock() orelse return s.refuse("another run is storing it");
        defer _ = c.close(lock);

        const base = @intFromPtr(image.mem.ptr);
        const same = try s.arena.alloc(u32, s.inputs.len);
        for (same, 0..) |*input, n| input.* = @intCast(n);
        var description: Description = .{};
        try description.add(s.arena, l, &s.notes, base, same);
        var first = try description.finish(s.arena) orelse return s.refuse("two names have one hash");
        const inputs = try s.arena.alloc(Input, s.inputs.len);
        s.identify(l.seen, inputs);

        const template: link.Template = p.template orelse .{ .start = p.data_len, .data_end = p.data_len, .end = p.data_len };
        const origin: u64 = image.code_len;
        var slots: std.ArrayList(Slot) = .empty;
        const initializers = try s.arena.alloc(std.ArrayList(Initializer), 1);
        initializers[0] = .empty;
        try initializersOf(s.arena, l, base, same, initializers);
        for (p.placements) |placement| {
            const loaded = l.objects.items[placement.object];
            const section = loaded.object.sections[placement.section];
            const at: u32 = @intCast(loaded.addresses[placement.section] - base);
            if (placement.group == .tdata or placement.group == .tbss) {
                try slots.append(s.arena, .{
                    .input = loaded.origin.input,
                    .part = .{ .at = at, .len = @intCast(section.size) },
                    .zero = @intFromBool(placement.group == .tbss),
                });
            }
        }
        first.slots = slots.items;
        first.initializers = initializers[0].items;
        first.unwind = program.unwind_info;
        var batch: Batch = .{
            .id = 0,
            .code = .{ .len = @intCast(p.code_len) },
            .data = .{ .at = @intCast(origin), .len = @intCast(p.data_len) },
            .filled = @intCast(p.data_filled),
            .eh_frame = partOf(program.eh_frame, base),
            .unwind = .{ .len = @intCast(program.unwind_info.len) },
            .stored = page,
        };
        var out = create(s.fresh(s.image_path)) orelse return s.refuse("cannot create the file");
        try writeBatch(s, &out, image, &batch, &s.notes);
        first.inputs = inputs;
        first.batches = &.{batch};
        s.close(&out, .{
            .manifest = 0,
            .runner = 0,
            .boot = 0,
            .code_size = image.code_len,
            .data_size = image.mem.len - image.code_len,
            .template = .{ origin + template.start, origin + template.data_end, origin + template.end, p.template_alignment },
        }, page + @as(u64, batch.code.len) + batch.filled, first);
        if (!s.publish(&out, s.image_path)) return s.refuse("cannot write the file");
        // It names the image it is of, so this only frees its place.
        _ = c.unlink(s.patch_path);
        s.explain("stored", .{});
    }

    /// What the inputs are, and a hash of what is in them: a build that writes the same file again is no edit.
    fn identify(s: *Store, seen: []const link.Seen, out: []Input) void {
        for (seen, out) |one, *input| input.* = .{ .identity = one.identity, .contents = hashOf(s.threadCount(), one.bytes), .batch = 0 };
    }

    // ---- Starting from the image --------------------------------------------------------------------------------

    fn load(s: *Store, dylibs: anytype) Refused!Start {
        const bytes = s.found orelse return s.refuse("there is no image yet");
        if (s.isMarked()) return s.refuse("the image is stored from the second such run on");
        const h, const first = try s.read(bytes);
        const t = h.template;
        if (t[0] > t[1] or t[1] > t[2] or t[2] > h.code_size + h.data_size or h.code_size + h.data_size > no_place) return s.refuse("the file is damaged");
        var second: Tables = .{ .inputs = first.inputs, .batches = first.batches, .initializers = first.initializers };
        var patch: []const u8 = &.{};
        var names_hashes = [2]u64{ h.hashes[1], second.hashed(1, true) };
        if (link.mapFile(s.patch_path)) |seen| if (s.read(seen.bytes)) |found| {
            if (found[0].of == h.check) {
                patch = seen.bytes;
                second = found[1];
                names_hashes[1] = found[0].hashes[1];
            }
        } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;

        var view: View = .{ .s = s, .h = h, .files = .{ bytes, patch }, .names_hashes = names_hashes, .first = first, .second = second, .now = try s.arena.dupe(Input, second.inputs), .changed = try s.arena.alloc(bool, s.inputs.len) };
        const edits = try view.compare();
        const image = pjit.JitImage.allocImage(@intCast(h.code_size), @intCast(h.data_size)) catch return s.refuse("cannot map the image");
        errdefer image.release();
        view.image = image;
        if (!try view.place(dylibs)) return s.refuse("the file is damaged");
        if (edits.changed > 0) try view.patch();
        const started = try view.finish();
        if (edits.changed > 0) s.explain("patched, {d} of {d} inputs changed", .{ edits.changed, s.inputs.len }) else s.explain("loaded", .{});
        if (edits.changed > 0 or edits.rewritten > 0) view.save() catch |err| s.explain("not stored: {s}", .{if (err == error.Refused) s.reason else @errorName(err)});
        return started;
    }
};

fn partOf(bytes: []const u8, base: u64) Part {
    return if (bytes.len == 0) .{} else .{ .at = @intCast(@intFromPtr(bytes.ptr) - base), .len = @intCast(bytes.len) };
}

fn statOf(path: []const u8) ?link.Identity {
    const z = std.posix.toPosixPath(path) catch return null;
    var stat: std.c.Stat = undefined;
    return if (std.c.stat(&z, &stat) == 0) .of(stat) else null;
}

/// Half as much again: an edit takes what the changed inputs take. The code has to stay within the reach of a branch;
/// the room costs neither memory nor disk until it is used.
fn roomFor(code_len: u64, data_len: u64) link.Room {
    const code = std.mem.alignForward(u64, code_len, page);
    return .{ .code = @min(code / 2 + (1 << 20), link.max_branch -| code), .data = data_len / 2 + (1 << 20) };
}

fn nameOf(tables: Tables, external: External) ?[:0]const u8 {
    if (@as(u64, external.at) + external.len >= tables.strings.len or tables.strings[external.at + external.len] != 0) return null;
    return tables.strings[external.at..][0..external.len :0];
}

/// A stored image on its way to be this process's program.
const View = struct {
    s: *Store,
    h: *const Header,
    /// The image and the patch.
    files: [2][]const u8,
    /// What their tables of names have to hash to.
    names_hashes: [2]u64,
    first: Tables,
    second: Tables,
    image: pjit.JitImage.Image = undefined,
    /// The inputs as they are now, and which have other contents than the image has from them.
    now: []Input,
    changed: []bool,
    /// The batches that hold nothing but changed inputs: their room is free again.
    freed: []const Batch = &.{},
    kept: []const Batch = &.{},
    /// What `patch` linked.
    patched: ?Batch = null,
    notes: link.Notes = .{},
    edits: std.ArrayList(Edit) = .empty,

    fn base(v: *const View) u64 {
        return @intFromPtr(v.image.mem.ptr);
    }

    /// Finds the inputs that changed, and the batches that no other input needs.
    fn compare(v: *View) !struct { changed: usize, rewritten: usize } {
        var rewritten: usize = 0;
        _ = link.parallel(v.s.threadCount(), v.now.len, 16, v, struct {
            fn work(x: *View, n: usize) bool {
                const input = &x.now[n];
                x.changed[n] = false;
                if (statOf(x.s.inputs[n].path)) |identity| if (std.meta.eql(identity, input.identity)) return true;
                x.changed[n] = true;
                return true;
            }
        }.work);
        // One at a time, each by several threads: an edit's inputs are few, and one of them may be most of the program.
        for (v.now, v.changed, v.s.inputs) |*input, *is_changed, from| if (is_changed.*) {
            const seen = link.mapFile(from.path) orelse continue;
            const contents = hashOf(v.s.threadCount(), seen.bytes);
            is_changed.* = contents != input.contents;
            input.identity = seen.identity;
            input.contents = contents;
            if (!is_changed.*) rewritten += 1;
        };
        var changed: usize = 0;
        for (v.changed) |one| changed += @intFromBool(one);
        var freed: std.ArrayList(Batch) = .empty;
        var kept: std.ArrayList(Batch) = .empty;
        for (v.second.batches) |batch| {
            const needed = batch.id == 0 or for (v.now, v.changed) |input, gone| {
                if (input.batch == batch.id and !gone) break true;
            } else false;
            try (if (needed) &kept else &freed).append(v.s.arena, batch);
        }
        v.freed = freed.items;
        v.kept = kept.items;
        if (v.freed.len > 0) {
            // Their room is about to be used again: nothing may be written there any more.
            v.second.pointers = try v.without(u32, v.second.pointers);
            v.second.bounds = try v.without(Bound, v.second.bounds);
            v.second.descriptors = try v.without(Descriptor, v.second.descriptors);
            v.second.edits = try v.without(Edit, v.second.edits);
        }
        return .{ .changed = changed, .rewritten = rewritten };
    }

    /// The entries of a table of places that are not in a freed batch.
    fn without(v: *const View, comptime T: type, entries: []const T) ![]const T {
        var out: std.ArrayList(T) = try .initCapacity(v.s.arena, entries.len);
        for (entries) |entry| {
            if (!v.isFreed(if (T == u32) entry else entry.at)) out.appendAssumeCapacity(entry);
        }
        return out.items;
    }

    /// Whether an address is in a batch that is no longer needed.
    fn isFreed(v: *const View, at: u32) bool {
        for (v.freed) |batch| if (batch.code.holds(at) or batch.data.holds(at)) return true;
        return false;
    }

    /// The code and data of a batch as the files have them.
    fn storedOf(v: *const View, batch: Batch) ?[2][]const u8 {
        const file = v.files[@intFromBool(batch.id != 0)];
        if (@as(u64, batch.stored) + batch.code.len + batch.filled > file.len) return null;
        const bytes = file[batch.stored..][0 .. @as(usize, batch.code.len) + batch.filled];
        return .{ bytes[0..batch.code.len], bytes[batch.code.len..] };
    }

    /// Copies the image in and gives it this run's addresses. False if the file is damaged.
    fn place(v: *View, dylibs: anytype) Refused!bool {
        for (v.kept) |batch| {
            if (batch.code.end() > v.image.code_len or batch.data.at < v.image.code_len or batch.data.end() > v.image.mem.len or batch.filled > batch.data.len) return false;
            const stored = v.storedOf(batch) orelse return false;
            for ([_]Part{ batch.code, batch.data }, stored, batch.hashes) |part, from, hash| {
                const Copy = struct { v: *View, at: u32, from: []const u8, code: bool, sum: *std.atomic.Value(u64) };
                var sum: std.atomic.Value(u64) = .init(from.len);
                _ = link.parallel(v.s.threadCount(), (from.len + chunk - 1) / chunk, 1, Copy{ .v = v, .at = part.at, .from = from, .code = part.at < v.image.code_len, .sum = &sum }, struct {
                    fn work(x: Copy, n: usize) bool {
                        const from_ = x.from[n * chunk .. @min((n + 1) * chunk, x.from.len)];
                        // Each thread has a write window of its own.
                        if (x.code) x.v.image.beginWrite() catch return false;
                        const into = x.v.image.mem[x.at + n * chunk ..][0..from_.len];
                        @memcpy(into, from_);
                        // Here, while the lines are in this core's cache; a patch flushes what it writes.
                        if (x.code) link.flush(into);
                        _ = x.sum.fetchAdd(hashOfChunk(x.from, n), .monotonic);
                        return true;
                    }
                }.work);
                if (sum.load(.monotonic) != hash) return false;
            }
        }
        v.image.beginWrite() catch return v.s.refuse("cannot write the image");
        for ([_]Tables{ v.first, v.second }) |tables| {
            const Rebase = struct { v: *View, sites: []const u32 };
            const batch_len = 1 << 14;
            const bad = link.parallel(v.s.threadCount(), (tables.pointers.len + batch_len - 1) / batch_len, 1, Rebase{ .v = v, .sites = tables.pointers }, struct {
                fn work(x: Rebase, n: usize) bool {
                    x.v.image.beginWrite() catch return false;
                    const start_of = x.v.base();
                    for (x.sites[n * batch_len .. @min((n + 1) * batch_len, x.sites.len)]) |at| {
                        const field = x.v.wordAt(at) orelse return false;
                        field.* +%= start_of;
                    }
                    return true;
                }
            }.work);
            if (bad != null) return false;
        }
        if (!dylibs.wait()) return v.s.refuse("a dynamic library cannot be loaded");
        for ([_]Tables{ v.first, v.second }) |tables| {
            const addresses = try v.s.arena.alloc(u64, tables.externals.len);
            for (tables.externals, addresses) |external, *address| {
                const name = nameOf(tables, external) orelse return false;
                address.* = try link.outsideAddress(name) orelse
                    if (external.weak != 0) 0 else return v.s.refuse("a dynamic library lacks a name it had");
            }
            for (tables.bounds) |bound| {
                const at = v.wordAt(bound.at) orelse return false;
                if (bound.external >= addresses.len) return false;
                at.* = addresses[bound.external] +% @as(u64, @bitCast(bound.addend));
            }
        }
        for (v.second.edits) |one| {
            if (one.len > one.bytes.len or @as(u64, one.at) + one.bytes.len > v.image.mem.len) return false;
            if (one.is_address != 0) {
                v.wordAt(one.at).?.* = std.mem.readInt(u64, &one.bytes, .little) +% v.base();
                continue;
            }
            const into = v.image.mem[one.at..][0..one.len];
            @memcpy(into, one.bytes[0..one.len]);
            if (one.at < v.image.code_len) link.flush(into);
        }
        return true;
    }

    fn wordAt(v: *const View, at: u32) ?*align(1) u64 {
        if (@as(u64, at) + 8 > v.image.mem.len) return null;
        return @ptrCast(v.image.mem.ptr + at);
    }

    // ---- What the image knows about a name ----------------------------------------------------------------------

    /// Whether an entry of the first tables that `input` put there still counts.
    fn isFirst(v: *const View, input: u32) bool {
        return input < v.second.inputs.len and v.second.inputs[input].batch == 0;
    }

    fn isChanged(v: *const View, input: u32) bool {
        return input < v.changed.len and v.changed[input];
    }

    /// Who defines a name in the image as stored.
    fn definition(v: *const View, hash: u64) ?Name {
        if (find(Name, v.second.names, hash)) |n| {
            if (v.second.names[n].input != Owner.unknown) return v.second.names[n];
        }
        const name = v.first.names[find(Name, v.first.names, hash) orelse return null];
        return if (Owner.isInput(name.input) and !v.isFirst(name.input)) null else name;
    }

    /// The uses of a name in what stays of the image.
    const Uses = struct {
        v: *const View,
        rest: [2][]const Use,

        fn next(u: *Uses) ?Use {
            for (&u.rest, 0..) |*rest, n| while (rest.len > 0) {
                const use = rest.*[0];
                rest.* = rest.*[1..];
                const stays = if (use.input == link.no_input)
                    !u.v.isFreed(use.at)
                else
                    !u.v.isChanged(use.input) and (n == 1 or u.v.isFirst(use.input));
                if (stays) return use;
            };
            return null;
        }
    };

    fn usesOf(v: *const View, hash: u64) Uses {
        var uses: Uses = .{ .v = v, .rest = .{ &.{}, &.{} } };
        for ([_]Tables{ v.first, v.second }, &uses.rest) |tables, *rest| {
            const name = tables.names[find(Name, tables.names, hash) orelse continue];
            if (@as(u64, name.uses) + name.count.n <= tables.uses.len) rest.* = tables.uses[name.uses..][0..name.count.n];
        }
        return uses;
    }

    /// Whether an input that stays needs the name. A GOT entry alone does not: who loads it is noted too.
    fn isUsed(v: *const View, hash: u64) bool {
        var uses = v.usesOf(hash);
        while (uses.next()) |use| if (use.input != link.no_input) return true;
        return false;
    }

    /// Whether an unchanged archive before `input` defines a name the image does not have from it: a link might take
    /// that one.
    fn isElsewhere(v: *const View, hash: u64, before: u32) bool {
        for ([_]Tables{ v.first, v.second }, 0..) |tables, n| {
            var at = find(Elsewhere, tables.elsewhere, hash) orelse continue;
            while (at < tables.elsewhere.len and tables.elsewhere[at].hash == hash) : (at += 1) {
                const input = tables.elsewhere[at].input;
                if (input < before and !v.isChanged(input) and (n == 1 or v.isFirst(input))) return true;
            }
        }
        return false;
    }

    /// Whether `input` defined the name before too, and the image had it from another.
    fn wasElsewhere(v: *const View, hash: u64, input: u32) bool {
        for ([_]Tables{ v.first, v.second }, 0..) |tables, n| {
            if (n == 0 and !v.isFirst(input)) continue;
            var at = find(Elsewhere, tables.elsewhere, hash) orelse continue;
            while (at < tables.elsewhere.len and tables.elsewhere[at].hash == hash) : (at += 1) {
                if (tables.elsewhere[at].input == input) return true;
            }
        }
        return false;
    }

    /// Before which input an archive that defines a name `input` has would be taken instead. Objects are linked first.
    fn precedence(v: *const View, input: u32) u32 {
        return if (v.s.inputs[input].kind == .archive) input else 0;
    }

    // ---- Patching -----------------------------------------------------------------------------------------------

    fn did(v: *View, l: *const link.Linker, result: anytype) Refused!@typeInfo(@TypeOf(result)).error_union.payload {
        return result catch |err| switch (err) {
            error.LinkFailed => {
                v.s.explain("{s}", .{std.mem.trimEnd(u8, l.messages.items, "\n")});
                return v.s.refuse("the changed inputs do not link into it");
            },
            error.OutOfMemory => |e| return e,
        };
    }

    /// Links the changed inputs into the room of the image and points what stays at them.
    fn patch(v: *View) Refused!void {
        const s = v.s;
        for ([_]Tables{ v.first, v.second }, v.names_hashes) |tables, hash| {
            if (tables.hashed(s.threadCount(), true) != hash) return s.refuse("the file is damaged");
        }
        const arena = s.arena;
        var inputs: std.ArrayList(link.Input) = .empty;
        var input_of: std.ArrayList(u32) = .empty;
        for (v.changed, 0..) |changed, n| if (changed) {
            try inputs.append(arena, s.inputs[n]);
            try input_of.append(arena, @intCast(n));
        };
        var l: link.Linker = .{ .gpa = arena, .threads = s.threads };
        try v.did(&l, l.addInputs(inputs.items));
        try v.resolve(&l, input_of.items);

        const plan = try v.did(&l, l.plan(arena));
        const code_size: u32 = @intCast(v.image.code_len);
        const batch: Batch = .{
            .id = for (v.kept, 1..) |_, id| {
                if (for (v.kept) |other| {
                    if (other.id == id) break false;
                } else true) break @intCast(id);
            } else unreachable,
            .code = try v.gap(plan.code_len, .{ .len = code_size }, "code"),
            .data = try v.gap(plan.data_len, .{ .at = code_size, .len = @intCast(v.image.mem.len - code_size) }, "data"),
            .filled = @intCast(plan.data_len),
            .eh_frame = .{},
            .unwind = .{},
        };
        const code_base = v.base() + batch.code.at;
        const data_base = v.base() + batch.data.at;
        const layout: link.Layout = .{ .got = data_base, .stubs = code_base + plan.stubs_at };
        l.settleSections(plan, code_base, data_base);
        try v.placeThreadLocals(&l, plan, input_of.items);
        l.settleGlobals(data_base);
        l.notes = &v.notes;
        try v.did(&l, l.fill(v.image, plan, layout));
        if (v.notes.refusal) |reason| return s.refuse(reason);
        if (l.hasThreadLocals(plan.placements)) {
            try v.did(&l, l.fillDescriptors(plan.placements, v.base() + v.h.template[0], v.base() + v.h.template[2], 0));
        }
        try v.editThreadLocals(&l, plan);
        for (l.globals.items) |g| {
            const by = if (g.definition == .object) g.definition.object else continue;
            const inside = link.isInside(l.objects.items[by.object], by.symbol);
            var uses = v.usesOf(g.hash);
            while (uses.next()) |use| {
                if (!inside) return s.refuse("a name in use is no address any more");
                try v.repoint(use, g.address);
            }
        }
        l.notes = null;
        const tables = try v.did(&l, l.unwindTables(arena, plan.placements, layout, v.base(), code_base, plan.code_len));
        link.flush(v.image.mem[batch.code.at..][0..batch.code.len]);

        for (l.seen, input_of.items) |seen, n| {
            // Written again since it was compared.
            if (!std.meta.eql(seen.identity, v.now[n].identity)) return s.refuse("an input changed while it was linked");
            v.now[n].batch = batch.id;
        }
        try v.settleInitializers(&l, input_of.items);
        var linked = batch;
        linked.eh_frame = partOf(tables.eh_frame, v.base());
        try v.describe(&l, input_of.items, linked, tables.info);
        v.patched = linked;
    }

    /// Finds everything the changed inputs name and everything that is needed from them, as a link of all inputs
    /// would, or refuses.
    fn resolve(v: *View, l: *link.Linker, input_of: []const u32) Refused!void {
        const s = v.s;
        const arena = s.arena;
        var wanted: std.AutoHashMapUnmanaged(u64, void) = .empty;
        for ([_]Tables{ v.first, v.second }, 0..) |tables, n| for (tables.names) |name| {
            if (!v.isChanged(name.input) or (n == 0 and !v.isFirst(name.input))) continue;
            if (name.hash == main_hash or v.isUsed(name.hash)) try wanted.put(arena, name.hash, {});
        };
        for (l.archives.items) |archive| {
            const input = input_of[archive.input];
            for (archive.table, archive.hashes) |entry, hash| {
                if (wanted.contains(hash)) {
                    const g = try v.did(l, l.global(.{ .name = entry.name.ptr[0..entry.name.len :0], .hash = hash }));
                    l.globals.items[g].weak_reference = false;
                    if (l.globals.items[g].definition == .undefined) try l.pending.append(arena, g);
                    continue;
                }
                const name = v.definition(hash) orelse continue;
                if (v.isChanged(name.input)) continue;
                if (!Owner.isInput(name.input) or (input < v.precedence(name.input) and !v.wasElsewhere(hash, input)))
                    return s.refuse("a changed input defines a name the image has from another");
            }
        }
        try v.did(l, l.resolveArchives(arena));
        for (l.globals.items) |*g| switch (g.definition) {
            .object => |by| {
                const input = input_of[l.objects.items[by.object].origin.input];
                var same = false;
                if (v.definition(g.hash)) |name| {
                    const both_weak = name.count.weak and g.weak;
                    if (!v.isChanged(name.input)) {
                        // Every crate has its copies of some helpers. Which one a link takes is settled by the order of
                        // the inputs, and is as it was.
                        if (!both_weak or name.at == no_place or !v.wasElsewhere(g.hash, input)) return s.refuse("a changed input defines a name the image has from another");
                        g.definition = .{ .image = v.base() + name.at };
                        continue;
                    }
                    if (g.weak and (!name.count.weak or name.input != input)) return s.refuse("a changed input may no longer be the first to define a name");
                    same = both_weak;
                }
                if (!same) {
                    if (g.repeated) return s.refuse("a name has two definitions");
                    if (v.isElsewhere(g.hash, v.precedence(input))) return s.refuse("an archive before a changed input defines a name of it");
                }
                _ = wanted.remove(g.hash);
            },
            .common => return s.refuse("a changed input has a common symbol"),
            .undefined => {
                if (v.definition(g.hash)) |name| if (name.input != Owner.outside and !v.isChanged(name.input)) {
                    if (name.at == no_place) return s.refuse("a changed input names what is no address in the image");
                    if (Owner.isInput(name.input) and !name.count.weak and v.isElsewhere(g.hash, v.precedence(name.input))) return s.refuse("two archives define a name a changed input uses");
                    g.definition = .{ .image = v.base() + name.at };
                    continue;
                };
                if (v.isElsewhere(g.hash, link.no_input)) return s.refuse("a changed input needs a part of an archive the image does not have");
            },
            .absolute, .image => {},
        };
        if (wanted.count() > 0) return s.refuse("a changed input lacks a name others use");
        try v.did(l, l.resolveDynamic());
    }

    /// Room for `len` bytes that no batch takes, a whole number of pages.
    fn gap(v: *const View, len: u64, within: Part, comptime which: []const u8) Refused!Part {
        const is_code = comptime std.mem.eql(u8, which, "code");
        var at: u64 = within.at;
        search: while (at + len <= within.end()) {
            for (v.kept) |batch| {
                const taken = if (is_code) batch.code else batch.data;
                if (at < taken.end() and taken.at < at + len) {
                    at = std.mem.alignForward(u64, taken.end(), page);
                    continue :search;
                }
            }
            return .{ .at = @intCast(at), .len = @intCast(len) };
        }
        return v.s.refuse("no room is left for the " ++ which ++ " of the changed inputs");
    }

    /// Thread-locals stay in the image's template, whose size is every thread's: a changed input gets the places its
    /// thread-locals had.
    fn placeThreadLocals(v: *View, l: *link.Linker, plan: link.Plan, input_of: []const u32) Refused!void {
        const taken = try v.s.arena.alloc(bool, v.first.slots.len);
        @memset(taken, false);
        for (plan.placements) |placement| {
            if (placement.group != .tdata and placement.group != .tbss) continue;
            const loaded = &l.objects.items[placement.object];
            const section = loaded.object.sections[placement.section];
            const alignment = link.sectionAlignment(section);
            loaded.addresses[placement.section] = for (v.first.slots, taken) |slot, *is_taken| {
                if (is_taken.* or slot.input != input_of[loaded.origin.input]) continue;
                if ((slot.zero != 0) != (placement.group == .tbss) or slot.part.len < section.size) continue;
                if (alignment > v.h.template[3] or (slot.part.at -% v.h.template[0]) % alignment != 0) continue;
                if (slot.part.at < v.h.template[0] or slot.part.end() > v.h.template[2]) continue;
                is_taken.* = true;
                break v.base() + slot.part.at;
            } else return v.s.refuse("the thread-locals of a changed input do not fit where they were");
        }
    }

    /// The first values of the thread-locals the patch linked are edits: they are in the image's template, not in the
    /// batch.
    fn editThreadLocals(v: *View, l: *const link.Linker, plan: link.Plan) Refused!void {
        const template: Part = .{ .at = @intCast(v.h.template[0]), .len = @intCast(v.h.template[2] - v.h.template[0]) };
        for (plan.placements) |placement| if (placement.group == .tdata) {
            const loaded = l.objects.items[placement.object];
            const at: u32 = @intCast(loaded.addresses[placement.section] - v.base());
            try v.edit(at, v.image.mem[at..][0..@intCast(loaded.object.sections[placement.section].size)]);
        };
        for (v.notes.bounds.items) |bound| {
            if (template.holds(@intCast(bound.at - v.base()))) return v.s.refuse("a thread-local of a changed input starts as an address in a library");
        }
        var n: usize = 0;
        for (v.notes.pointers.items) |pointer| {
            const at: u32 = @intCast(pointer.at - v.base());
            if (!template.holds(at)) {
                v.notes.pointers.items[n] = pointer;
                n += 1;
                continue;
            }
            // Edits to one place replace each other, and those of the plain bytes are at every eighth.
            if (at % 8 != 0) return v.s.refuse("a thread-local of a changed input starts as an address out of line");
            try v.edits.append(v.s.arena, .{ .at = at, .len = 8, .is_address = 1, .bytes = @bitCast(pointer.to -% v.base()) });
        }
        v.notes.pointers.shrinkRetainingCapacity(n);
    }

    /// Points a use at the new address of its name.
    fn repoint(v: *View, use: Use, address: u64) Refused!void {
        const how = std.enums.fromInt(link.Notes.How, use.how) orelse return v.s.refuse("the file is damaged");
        if (how == .slot) return;
        const len: u32 = if (how == .pointer) 8 else 4;
        if (@as(u64, use.at) + len > v.image.mem.len) return v.s.refuse("the file is damaged");
        const to = address +% @as(u64, @bitCast(@as(i64, use.addend)));
        const pc = v.base() + use.at;
        const bytes = v.image.mem[use.at..];
        if (how == .pointer) {
            std.mem.writeInt(u64, bytes[0..8], to, .little);
            return v.edits.append(v.s.arena, .{ .at = use.at, .len = 8, .is_address = 1, .bytes = @bitCast(to -% v.base()) });
        }
        const inst = std.mem.readInt(u32, bytes[0..4], .little);
        const new = switch (how) {
            .branch => branch: {
                const delta: i64 = @bitCast(to -% pc);
                if (delta & 3 != 0 or delta < -link.max_branch or delta >= link.max_branch) return v.s.refuse("a call does not reach the changed code");
                break :branch link.branchTo(inst, delta);
            },
            // Both within the image, which is under 4 GiB.
            .page => link.pageTo(inst, @as(i64, @bitCast(to >> 12)) - @as(i64, @bitCast(pc >> 12))),
            .page_offset => link.patchPageOffset(inst, to & 0xfff) orelse return v.s.refuse("an instruction cannot name the new address"),
            .fixed => return v.s.refuse("a changed input is named in a way that cannot be redone"),
            .pointer, .slot => unreachable,
        };
        std.mem.writeInt(u32, bytes[0..4], new, .little);
        link.flush(bytes[0..4]);
        return v.edit(use.at, std.mem.asBytes(&new));
    }

    /// Puts the static constructors of the changed inputs where those they had were.
    fn settleInitializers(v: *View, l: *const link.Linker, input_of: []const u32) Refused!void {
        const arena = v.s.arena;
        const new = try arena.alloc(std.ArrayList(Initializer), input_of.len);
        @memset(new, .empty);
        try initializersOf(arena, l, v.base(), input_of, new);
        var all: std.ArrayList(Initializer) = .empty;
        for (v.second.initializers) |initializer| {
            if (!v.isChanged(initializer.input)) {
                try all.append(arena, initializer);
            } else for (input_of, new) |input, *own| if (input == initializer.input) {
                try all.appendSlice(arena, own.items);
                own.clearRetainingCapacity();
            };
        }
        for (new) |own| if (own.items.len > 0) return v.s.refuse("a changed input has its first static constructor");
        v.second.initializers = all.items;
    }

    /// Notes that the patch puts `bytes` at `start`.
    fn edit(v: *View, start: u32, bytes: []const u8) Refused!void {
        var at: usize = 0;
        while (at < bytes.len) {
            const len = @min(8, bytes.len - at);
            var piece: Edit = .{ .at = @intCast(start + at), .len = @intCast(len), .bytes = @splat(0) };
            @memcpy(piece.bytes[0..len], bytes[at..][0..len]);
            try v.edits.append(v.s.arena, piece);
            at += len;
        }
    }

    /// The second tables of the patched image: what earlier edits left, and what this one adds.
    fn describe(v: *View, l: *const link.Linker, input_of: []const u32, batch: Batch, unwind_info: []const u8) Refused!void {
        const arena = v.s.arena;
        const old = v.second;
        var d: Description = .{ .known = .empty };
        for (old.names) |name| {
            const stays = Owner.isInput(name.input) and !v.isChanged(name.input);
            const index = try d.addName(arena, .{ .hash = name.hash, .at = name.at, .input = if (stays) name.input else Owner.unknown, .count = .{ .weak = stays and name.count.weak } });
            if (@as(u64, name.uses) + name.count.n > old.uses.len) return v.s.refuse("the file is damaged");
            var uses: Uses = .{ .v = v, .rest = .{ &.{}, old.uses[name.uses..][0..name.count.n] } };
            while (uses.next()) |use| try d.references.append(arena, .{ .name = index, .use = use });
        }
        const external_of = try arena.alloc(u32, old.externals.len);
        @memset(external_of, link.none);
        for (old.bounds) |bound| {
            const external = old.externals[bound.external];
            if (external_of[bound.external] == link.none) {
                const name = nameOf(old, external) orelse return v.s.refuse("the file is damaged");
                external_of[bound.external] = try d.addExternal(arena, name, external.weak != 0);
                _ = try d.addName(arena, .{ .hash = std.hash_map.hashString(name), .at = no_place, .input = Owner.outside });
            }
            try d.bounds.append(arena, .{ .at = bound.at, .external = external_of[bound.external], .addend = bound.addend });
        }
        for (old.elsewhere) |entry| if (!v.isChanged(entry.input)) try d.elsewhere.append(arena, entry);
        try d.pointers.appendSlice(arena, old.pointers);
        try d.descriptors.appendSlice(arena, old.descriptors);
        try d.add(arena, l, &v.notes, v.base(), input_of);
        var tables = try d.finish(arena) orelse return v.s.refuse("two names have one hash");

        var batches: std.ArrayList(Batch) = .empty;
        var info: std.ArrayList(u8) = .empty;
        for (v.kept) |kept| {
            var moved = kept;
            if (kept.id != 0) {
                if (kept.unwind.end() > old.unwind.len) return v.s.refuse("the file is damaged");
                moved.unwind.at = @intCast(info.items.len);
                try info.appendSlice(arena, old.unwind[kept.unwind.at..][0..kept.unwind.len]);
                try info.appendNTimes(arena, 0, (8 - info.items.len % 8) % 8);
            }
            try batches.append(arena, moved);
        }
        var new = batch;
        new.unwind = .{ .at = @intCast(info.items.len), .len = @intCast(unwind_info.len) };
        try info.appendSlice(arena, unwind_info);
        try batches.append(arena, new);
        tables.inputs = v.now;
        tables.batches = batches.items;
        tables.unwind = info.items;
        tables.initializers = v.second.initializers;
        tables.edits = old.edits;
        v.second = tables;
    }

    /// Hands the image to the process: thread-locals, unwinding, and where it starts.
    fn finish(v: *View) Refused!Start {
        const s = v.s;
        const mem = v.image.mem;
        const t = v.h.template;
        if (t[2] > t[0] or v.first.descriptors.len + v.second.descriptors.len > 0) {
            const key = tls.setup(mem[@intCast(t[0])..@intCast(t[1])], @intCast(t[2] - t[0]), @intCast(t[3])) catch return s.refuse("cannot set up the thread-locals");
            for ([_]Tables{ v.first, v.second }) |tables| for (tables.descriptors) |descriptor| {
                if (@as(u64, descriptor.at) + @sizeOf(tls.Descriptor) > mem.len or descriptor.offset > t[2] - t[0]) return s.refuse("the file is damaged");
                const at: *align(1) tls.Descriptor = @ptrCast(mem.ptr + descriptor.at);
                at.* = .{ .thunk = @ptrCast(&tls.thunk), .key = key, .offset = descriptor.offset };
            };
        }
        var ranges: std.ArrayList(unwind.Range) = .empty;
        for (v.second.batches) |batch| {
            const info = if (batch.id == 0) v.first.unwind else v.second.unwind;
            if (batch.unwind.end() > info.len or batch.eh_frame.end() > mem.len) return s.refuse("the file is damaged");
            try ranges.append(s.arena, .{
                .code = mem[batch.code.at..][0..batch.code.len],
                .base = v.base(),
                .unwind_info = info[batch.unwind.at..][0..batch.unwind.len],
                .eh_frame = mem[batch.eh_frame.at..][0..batch.eh_frame.len],
            });
        }
        unwind.register(ranges.items) catch return s.refuse("libunwind refused the unwind info");
        // The code was flushed as it was written.
        link.seal(v.image, &.{}) catch return s.refuse("cannot make the code executable");
        const main = v.definition(main_hash) orelse return s.refuse("the file is damaged");
        if (main.at >= v.image.code_len) return s.refuse("the file is damaged");
        const initializers = try s.arena.alloc(link.Initializer, v.second.initializers.len);
        for (v.second.initializers, initializers) |from, *to| to.* = @ptrFromInt((v.wordAt(from.at) orelse return s.refuse("the file is damaged")).*);
        return .{ .main = @ptrFromInt(v.base() + main.at), .initializers = initializers };
    }

    /// Writes the patch anew.
    fn save(v: *View) !void {
        const s = v.s;
        const lock = s.takeLock() orelse return s.refuse("another run is storing it");
        defer _ = c.close(lock);
        // Another run may have put a newer image there since.
        const there = statOf(s.image_path) orelse return s.refuse("the image is gone");
        if (!std.meta.eql(there, s.found_as)) return s.refuse("another run stored the image");
        var out = Store.create(s.fresh(s.patch_path)) orelse return s.refuse("cannot create the file");
        var tables = v.second;
        tables.inputs = v.now;
        const batches = try s.arena.dupe(Batch, tables.batches);
        var at: u64 = page;
        for (batches) |*batch| if (batch.id != 0) {
            const from = batch.*;
            batch.stored = @intCast(at);
            if (v.patched != null and v.patched.?.id == batch.id) {
                try writeBatch(s, &out, v.image, batch, &v.notes);
            } else for (v.storedOf(from) orelse return s.refuse("the file is damaged"), [_]u64{ 0, from.code.len }) |bytes, offset| {
                out.put(at + offset, bytes);
            }
            at += @as(u64, batch.code.len) + batch.filled;
        };
        tables.batches = batches;
        tables.edits = try v.allEdits();
        var h = v.h.*;
        h.of = v.h.check;
        s.close(&out, h, at, tables);
        if (!s.publish(&out, s.patch_path)) return s.refuse("cannot write the file");
    }

    /// Those of earlier patches and of this one, which come last and win.
    fn allEdits(v: *View) ![]const Edit {
        const all = try std.mem.concat(v.s.arena, Edit, &.{ v.second.edits, v.edits.items });
        // Stable: of several to one place, the last stays.
        std.sort.block(Edit, all, {}, struct {
            fn less(_: void, a: Edit, b: Edit) bool {
                return a.at < b.at;
            }
        }.less);
        var n: usize = 0;
        for (all, 1..) |one, next| {
            if (next < all.len and all[next].at == one.at) continue;
            all[n] = one;
            n += 1;
        }
        return all[0..n];
    }
};

const main_hash = std.hash_map.hashString("_main");

// ---- Tests ------------------------------------------------------------------------------------------------------
// What needs a program is in tests/support/jit-image.py.

const testing = std.testing;

test "the words of ZRUST_JIT_IMAGE" {
    try testing.expectEqual(Options{}, Options.parse(""));
    try testing.expectEqual(Options{ .off = true }, Options.parse("off"));
    try testing.expectEqual(Options{ .always = true, .explain = true }, Options.parse("always, explain,unheard-of"));
}

test "finding a name by its hash" {
    const at = struct {
        fn at(hash: u64) Elsewhere {
            return .{ .hash = hash, .input = 0 };
        }
    }.at;
    const max = std.math.maxInt(u64);
    const table = [_]Elsewhere{ at(0), at(3), at(3), at(3), at(1 << 40), at(max - 1), at(max) };
    for (table) |entry| {
        const n = find(Elsewhere, &table, entry.hash).?;
        try testing.expectEqual(entry.hash, table[n].hash);
        try testing.expect(n == 0 or table[n - 1].hash != entry.hash);
    }
    for ([_]u64{ 1, 2, 4, (1 << 40) + 1, max - 2 }) |hash| try testing.expectEqual(null, find(Elsewhere, &table, hash));
    try testing.expectEqual(null, find(Elsewhere, &.{}, 3));
    try testing.expectEqual(0, find(Elsewhere, &.{ at(7), at(7) }, 7).?);
}

test "tables outside the file" {
    const bytes: [256]u8 align(8) = @splat(0);
    const empty: Directory = @splat(.{ .at = 0, .count = 0 });
    try testing.expect(decode(&bytes, &empty) != null);
    for ([_]@typeInfo(Directory).array.child{
        .{ .at = 0, .count = std.math.maxInt(u64) },
        .{ .at = std.math.maxInt(u64) - 7, .count = 1 },
        .{ .at = 248, .count = 1 },
        .{ .at = 4, .count = 1 },
        .{ .at = 264, .count = 0 },
    }) |entry| {
        var directory = empty;
        directory[0] = entry;
        try testing.expectEqual(null, decode(&bytes, &directory));
    }
}
