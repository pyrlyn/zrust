//! The code generator of unoptimized builds: a ZRMIR module straight to an object file through zjit, without LLVM.
//!
//! zjit (github.com/pyrlyn/zjit) compiles a small register IR into machine code and writes ELF and Mach-O relocatable
//! objects. This file makes the object: the symbols, the global memory and the shims rustc asks for. `zjit/body.zig`
//! turns each MIR body into zjit IR.
//!
//! What zjit cannot compile is refused, never approximated: `compile` fails with a diagnostic, and the caller compiles
//! the module with LLVM instead (or reports the failure, when zjit was asked for by name). `docs/ZJIT.md` lists what is
//! refused and why.

const std = @import("std");
const zjit = @import("pyrlyn_jit");

const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;
const consts = @import("consts.zig");
const body = @import("zjit/body.zig");

const object = zjit.object;
const native_barrier = @import("native_barrier.zig");
const macho_symbols = @import("macho_symbols.zig");
const times = @import("times.zig");

/// The pointer width zjit generates code for.
pub const pointer_bytes = 8;

/// The longest excerpt of ZRMIR a refusal quotes, in bytes: a longer one is cut and ends in `snippet_ellipsis`.
pub const snippet_max = 160;
const snippet_ellipsis = "...";
/// Line 0 is no line of any file.
pub const no_line = 0;

/// One thing zjit refused in a unit, and where, for `ZRUST_ZJIT_VERBOSE=2` (`describeRefusals`).
pub const Refusal = struct {
    /// The function or static it is in; empty when it is the unit as a whole (its debug info).
    item: []const u8 = "",
    /// The block and the statement in the body of `item`; the statement after the last is the terminator.
    at: ?Location = null,
    /// Where that statement is in the source, as `file:line:column`.
    span: ?[]const u8 = null,
    /// Why, in the words of the diagnostic, without the place.
    reason: []const u8,
    /// The ZRMIR the refusal is about, as JSON, cut at `snippet_max` bytes.
    snippet: ?[]const u8 = null,

    pub const Location = struct { block: usize, statement: usize };

    /// The refusal with all its text in `allocator`: one is made in the arena of the item it is in, which dies first.
    fn copy(refusal: Refusal, allocator: std.mem.Allocator) error{OutOfMemory}!Refusal {
        return .{
            .item = try allocator.dupe(u8, refusal.item),
            .at = refusal.at,
            .span = if (refusal.span) |span| try allocator.dupe(u8, span) else null,
            .reason = try allocator.dupe(u8, refusal.reason),
            .snippet = if (refusal.snippet) |snippet| try allocator.dupe(u8, snippet) else null,
        };
    }
};

/// The JSON of a piece of ZRMIR, cut at `snippet_max` bytes, and never inside a UTF-8 sequence.
pub fn snippetOf(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    const json = try std.json.Stringify.valueAlloc(arena, value, .{});
    if (json.len <= snippet_max) return json;
    var cut = snippet_max - snippet_ellipsis.len;
    while (cut > 0 and json[cut] & utf8_continuation_mask == utf8_continuation) cut -= 1;
    return std.mem.concat(arena, u8, &.{ json[0..cut], snippet_ellipsis });
}

/// The top bits of a byte that continues a UTF-8 sequence.
const utf8_continuation_mask = 0xc0;
const utf8_continuation = 0x80;

/// The lines `ZRUST_ZJIT_VERBOSE=2` prints under a unit zjit refused: one for each refusal, numbered, with its item,
/// block and statement and source position where it has them, and an indented line with its ZRMIR.
pub fn describeRefusals(arena: std.mem.Allocator, refusals: []const Refusal) error{OutOfMemory}![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    for (refusals, 1..) |refusal, number| {
        try text.print(arena, "refused {d}/{d} in ", .{ number, refusals.len });
        if (refusal.item.len == 0) try text.appendSlice(arena, "the unit") else try text.print(arena, "`{s}`", .{refusal.item});
        if (refusal.at) |at| try text.print(arena, " bb{d}[{d}]", .{ at.block, at.statement });
        if (refusal.span) |span| try text.print(arena, " at {s}", .{span});
        try text.print(arena, ": {s}\n", .{refusal.reason});
        if (refusal.snippet) |snippet| try text.print(arena, "    zrmir: {s}\n", .{snippet});
    }
    return text.items;
}

test {
    _ = body;
}

test describeRefusals {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try describeRefusals(arena, &.{
        .{ .reason = "debug info of line directives alone is not supported by zjit" },
        .{ .item = "f", .at = .{ .block = 3, .statement = 1 }, .span = "src/main.rs:7:5", .reason = "the intrinsic `atomic_load` is not supported by zjit", .snippet = "{\"call\":{}}" },
        .{ .item = "g", .reason = "a C-variadic function is not supported by zjit" },
    });
    try std.testing.expectEqualStrings(
        \\refused 1/3 in the unit: debug info of line directives alone is not supported by zjit
        \\refused 2/3 in `f` bb3[1] at src/main.rs:7:5: the intrinsic `atomic_load` is not supported by zjit
        \\    zrmir: {"call":{}}
        \\refused 3/3 in `g`: a C-variadic function is not supported by zjit
        \\
    , text);
}

test "Refusal.copy outlives the arena of its item" {
    var keep_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer keep_state.deinit();
    var item_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    const item = item_state.allocator();
    const made: Refusal = .{
        .item = try item.dupe(u8, "f"),
        .at = .{ .block = 2, .statement = 0 },
        .span = try item.dupe(u8, "src/lib.rs:1:1"),
        .reason = try item.dupe(u8, "the intrinsic `x` is not supported by zjit"),
        .snippet = try item.dupe(u8, "{}"),
    };
    const kept = try made.copy(keep_state.allocator());
    // The item's arena dies first: what was copied must not point into it.
    item_state.deinit();
    try std.testing.expectEqualStrings("f", kept.item);
    try std.testing.expectEqual(made.at, kept.at);
    try std.testing.expectEqualStrings("src/lib.rs:1:1", kept.span.?);
    try std.testing.expectEqualStrings("the intrinsic `x` is not supported by zjit", kept.reason);
    try std.testing.expectEqualStrings("{}", kept.snippet.?);
    const bare = try (Refusal{ .reason = "r" }).copy(keep_state.allocator());
    try std.testing.expectEqual(null, bare.span);
    try std.testing.expectEqual(null, bare.snippet);
}

test snippetOf {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("{\"a\":1}", try snippetOf(arena, .{ .a = 1 }));
    // A two-byte character over and over: the cut must not fall inside one.
    const accented = "\u{e9}";
    const text = try arena.alloc(u8, accented.len * snippet_max);
    for (0..snippet_max) |at| @memcpy(text[at * accented.len ..][0..accented.len], accented);
    const long = try snippetOf(arena, .{ .text = text });
    try std.testing.expect(long.len <= snippet_max);
    try std.testing.expect(std.mem.endsWith(u8, long, snippet_ellipsis));
    try std.testing.expect(std.unicode.utf8ValidateSlice(long));
}

/// Everything the lowering of one module shares.
pub const Unit = struct {
    /// Where the lowering allocates: `keep` outside any item, and while a static or a function is lowered the arena
    /// of that item alone (`lowerItem`), which is reset once it is done. What outlives an item is copied to `keep`.
    arena: std.mem.Allocator,
    /// What lives as long as the module: the refusals and the diagnostic of an item that failed.
    keep: std.mem.Allocator,
    source: *const schema.Module,
    diagnostic: *zrmir.Diagnostic,
    module: *object.Module,
    /// By allocation: its object symbol, once something points at it.
    allocs: []?u32,
    /// By symbol: whether the unit defines it with internal linkage, so that it is reached PC-relative rather than
    /// through the global offset table.
    internal: []bool,
    /// By symbol: the function of the unit that defines it, whose body a call may take in place of calling it.
    bodies: []?*const schema.Function,
    /// How many constants have been given memory of their own, to name the next one.
    constants: u32 = 0,
    /// Whether the local ISB SY leaf has already been defined in this codegen unit.
    isb_sy: bool = false,
    /// Mach-O source statics that need exact symbol-level linker retention.
    kept_by_linker: std.ArrayList([]const u8) = .empty,
    /// Every refusal of the unit, when all of them are reported (`ZRUST_ZJIT_VERBOSE=2`). Null stops at the first.
    refusals: ?*std.ArrayList(Refusal) = null,

    /// Whether the lowering goes on past a refusal, to report every one.
    pub fn reporting(u: *const Unit) bool {
        return u.refusals != null;
    }

    /// How many refusals are recorded so far.
    pub fn recorded(u: *const Unit) usize {
        return if (u.refusals) |list| list.items.len else 0;
    }

    /// Records a refusal, whose reason is the diagnostic, and clears the diagnostic for the next one.
    pub fn record(u: *const Unit, refusal: Refusal) codegen.Error!void {
        try u.refusals.?.append(u.keep, try refusal.copy(u.keep));
        u.diagnostic.* = .{};
    }

    /// After `item` failed with `err`: when every refusal is reported, records it (unless the body recorded its own
    /// since `before`) and lets the caller go on with the next item. Anything else is passed on.
    fn keepGoing(u: *const Unit, err: codegen.Error, item: []const u8, before: usize) codegen.Error!void {
        if (err != error.CodegenFailed or !u.reporting()) return err;
        if (u.recorded() == before) return u.record(.{ .item = item, .reason = u.diagnostic.message });
        u.diagnostic.* = .{};
    }

    /// Where a span is in the source, as `file:line:column`; null for one at no line.
    pub fn spanText(u: *const Unit, id: schema.SpanId) codegen.Error!?[]const u8 {
        const span = &u.source.spans[id.index()];
        if (span.start_line == no_line) return null;
        const file = &u.source.files[span.file.index()];
        return try std.fmt.allocPrint(u.arena, "{s}:{d}:{d}", .{ file.name, span.start_line, span.start_col });
    }

    /// Refuses what zjit does not compile. The caller falls back to LLVM, which can.
    /// The path a `loc` names a file by: as it is where it is absolute, otherwise under the directory it was found in.
    pub fn sourcePath(u: *const Unit, id: schema.FileId) codegen.Error![]const u8 {
        const file = &u.source.files[id.index()];
        const path = if (file.directory.len == 0 or std.fs.path.isAbsolute(file.name))
            file.name
        else
            try std.fs.path.join(u.arena, &.{ file.directory, file.name });
        try checkPath(u, path);
        return path;
    }

    pub fn unsupported(u: *const Unit, comptime what: []const u8, args: anytype) codegen.Error {
        return codegen.fail(u.diagnostic, u.arena, what ++ " is not supported by zjit", args);
    }

    /// For input that passed the validator and still contradicts itself.
    pub fn malformed(u: *const Unit, comptime what: []const u8, args: anytype) codegen.Error {
        return codegen.fail(u.diagnostic, u.arena, "the ZRMIR is inconsistent: " ++ what, args);
    }

    pub fn typeOf(u: *const Unit, id: schema.TypeId) *const schema.Type {
        return &u.source.types[id.index()];
    }

    /// The type as a message names it, for `{f}`.
    pub fn typeLabel(u: *const Unit, id: schema.TypeId) zrmir.TypeLabel {
        return .of(u.source, id);
    }

    pub fn layoutOf(u: *const Unit, id: schema.LayoutId) *const schema.Layout {
        return &u.source.layouts[id.index()];
    }

    /// How the function of a symbol is called.
    pub fn abiOf(u: *const Unit, id: schema.SymbolId) codegen.Error!*const schema.FnAbi {
        const symbol = &u.source.symbols[id.index()];
        return switch (symbol.kind) {
            .@"fn" => |kind| &u.source.fn_abis[kind.abi.index()],
            .static => u.malformed("the static `{s}` is used as a function", .{symbol.name}),
        };
    }

    /// The object symbol of a ZRMIR symbol, undefined until the unit defines it.
    pub fn symbolOf(u: *const Unit, id: schema.SymbolId) codegen.Error!u32 {
        return u.named(u.source.symbols[id.index()].name);
    }

    pub fn named(u: *const Unit, name: []const u8) codegen.Error!u32 {
        // zjit's IR text separates by white space and comments with `#`; rustc's symbol names have neither. A body is
        // built without that text, but the shims are written in it, and so is the IR a failure quotes.
        if (std.mem.findAny(u8, name, " \t\r\n#") != null) return u.unsupported("the symbol name `{s}`", .{name});
        return u.module.symbol(name) catch |err| u.objectFailed(err);
    }

    /// The local native barrier leaf is reusable only inside this unit. Never alias a user symbol
    /// (including one that has not yet been lowered); on collision preserve the ordinary fallback.
    pub fn isbSy(u: *Unit) codegen.Error![]const u8 {
        const name = native_barrier.symbol_name;
        if (u.isb_sy) return name;
        for (u.source.symbols) |item| {
            if (std.mem.eql(u8, item.name, name)) return u.unsupported("the local ISB helper name colliding with a source symbol", .{});
        }
        for (u.module.symbols.items) |item| {
            if (std.mem.eql(u8, item.name, name)) return u.unsupported("the local ISB helper name already in use", .{});
        }
        _ = native_barrier.define(u.module) catch |err| return u.objectFailed(err);
        u.isb_sy = true;
        return name;
    }

    pub fn objectFailed(u: *const Unit, err: anyerror) codegen.Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return codegen.fail(u.diagnostic, u.arena, "zjit could not write the object: {s}", .{@errorName(err)});
    }

    /// What a pointer to `offset` bytes into an allocation is.
    pub fn allocAddress(u: *Unit, id: schema.AllocId, offset: u64) codegen.Error!Address {
        switch (u.source.allocs[id.index()]) {
            .memory => |*allocation| {
                // Memory of no bytes has no address of its own: rustc makes a pointer into it the alignment itself.
                if (allocation.memory.bytes.len == 0) return .{ .number = allocation.@"align" +% offset };
                return .{ .symbol = .{ .sym = try u.anonymous(id, allocation), .addend = offset, .direct = true } };
            },
            .function => |callee| return .{ .symbol = .{
                .sym = try u.symbolOf(callee.symbol),
                .addend = offset,
                .direct = u.internal[callee.symbol.index()],
            } },
            .static => |item| {
                const symbol = &u.source.symbols[item.symbol.index()];
                if (symbol.kind == .static and symbol.kind.static.thread_local) {
                    return u.unsupported("a pointer to the thread-local static `{s}`", .{symbol.name});
                }
                return .{ .symbol = .{
                    .sym = try u.symbolOf(item.symbol),
                    .addend = offset,
                    .direct = u.internal[item.symbol.index()],
                } };
            },
            // The memory an unsizing cast points a new trait object at.
            .vtable => |vtable| return u.allocAddress(vtable.alloc, offset),
            // Nothing is addressed: the offset is a piece of the hash of the type, and the pointer is that number.
            .type_id => return .{ .number = offset },
        }
    }

    /// The object symbol of memory without a name, made the first time something points at it.
    fn anonymous(u: *Unit, id: schema.AllocId, allocation: *const schema.Allocation) codegen.Error!u32 {
        if (u.allocs[id.index()]) |known| return known;
        const sym = try u.named(try std.fmt.allocPrint(u.arena, "__zjit_alloc_{d}", .{id.index()}));
        // Known before the contents are written: they may point back at it.
        u.allocs[id.index()] = sym;
        try u.data(sym, .local, allocation.mutable, &allocation.memory, allocation.@"align");
        return sym;
    }

    /// Memory of its own for the value of a constant that is not a scalar, to copy the value from.
    pub fn constant(u: *Unit, memory: *const schema.Memory, alignment: u64) codegen.Error!u32 {
        defer u.constants += 1;
        const sym = try u.named(try std.fmt.allocPrint(u.arena, "__zjit_const_{d}", .{u.constants}));
        try u.data(sym, .local, false, memory, alignment);
        return sym;
    }

    /// Defines `sym` as global memory with the contents `memory`.
    pub fn data(
        u: *Unit,
        sym: u32,
        binding: object.Binding,
        mutable: bool,
        memory: *const schema.Memory,
        alignment: u64,
    ) codegen.Error!void {
        const value = try u.contents(memory, alignment);
        const kind: object.SectionKind = if (mutable) .data else if (value.relocs.len != 0) .relro else .rodata;
        u.module.addData(sym, binding, kind, value.bytes, value.@"align", value.relocs) catch |err| return u.objectFailed(err);
    }

    /// Each slot must point at a function entry. A data pointer has the same width and relocation count.
    fn initializerArray(u: *const Unit, memory: *const schema.Memory, alignment: u64) bool {
        if (alignment < pointer_bytes or memory.relocs.len == 0 or memory.bytes.len != memory.relocs.len * pointer_bytes * 2) return false;
        // ZRMIR encodes each byte as two characters. All pointer addends must be zero.
        for (memory.bytes) |byte| if (byte != '0') return false;
        for (memory.relocs, 0..) |reloc, i| {
            if (reloc.offset != i * pointer_bytes or u.source.allocs[reloc.alloc.index()] != .function) return false;
        }
        return true;
    }

    /// Defines `sym` as entries of the loader's initializers: function pointers it calls before `main`, as the
    /// `ctor` crate places them. Anything but whole pointers is refused, since the loader reads every 8 bytes as one.
    pub fn initializers(u: *Unit, sym: u32, binding: object.Binding, memory: *const schema.Memory, alignment: u64, name: []const u8) codegen.Error!void {
        if (!u.initializerArray(memory, alignment)) {
            return u.unsupported("the static `{s}` among the initializers that is not an array of function pointers", .{name});
        }
        const value = try u.contents(memory, alignment);
        u.module.addData(sym, binding, .init_array, value.bytes, value.@"align", value.relocs) catch |err| return u.objectFailed(err);
    }

    /// Defines `sym` as a thread-local variable: every thread has its own copy, which starts as `memory`.
    pub fn threadLocal(u: *Unit, sym: u32, binding: object.Binding, memory: *const schema.Memory, alignment: u64) codegen.Error!void {
        const value = try u.contents(memory, alignment);
        u.module.addTls(sym, binding, value.bytes, value.@"align", value.relocs) catch |err| return u.objectFailed(err);
    }

    /// zjit reaches a thread-local variable only through the dynamic models, which find it with a call: refuses a
    /// target that asks for another way.
    pub fn dynamicTls(u: *const Unit) codegen.Error!void {
        switch (u.source.target.tls_model) {
            // The general dynamic sequence finds a variable of this module too.
            .general_dynamic, .local_dynamic => {},
            else => |model| return u.unsupported("the thread-local storage model `{s}`", .{@tagName(model)}),
        }
    }

    const Contents = struct { bytes: []const u8, @"align": u32, relocs: []const object.DataReloc };

    /// The bytes of global memory and the pointers in them, which the linker fills in.
    fn contents(u: *Unit, memory: *const schema.Memory, alignment: u64) codegen.Error!Contents {
        if (alignment > object.max_align) return u.unsupported("global memory aligned to {d} bytes", .{alignment});
        const size = memory.bytes.len / 2;
        const bytes = try u.arena.alloc(u8, size);
        // Bytes that are not initialised may be anything; zero is one of the things.
        for (bytes, 0..) |*byte, at| byte.* = consts.byteAt(memory, at) orelse 0;
        var relocs: std.ArrayList(object.DataReloc) = .empty;
        for (memory.relocs) |reloc| {
            const at = std.math.cast(usize, reloc.offset) orelse size;
            if (at > size or size - at < pointer_bytes) return u.malformed("a pointer past the end of global memory", .{});
            // The bytes at a relocation say how far into its target the pointer points.
            const addend = consts.integerOf(u.source, memory, at, pointer_bytes)[0];
            switch (try u.allocAddress(reloc.alloc, addend)) {
                .number => |number| std.mem.writeInt(u64, bytes[at..][0..pointer_bytes], number, .little),
                .symbol => |target| {
                    @memset(bytes[at..][0..pointer_bytes], 0);
                    try relocs.append(u.arena, .{ .at = at, .sym = target.sym, .addend = @bitCast(target.addend) });
                },
            }
        }
        // `max_align` bounds the alignment, so it fits.
        return .{ .bytes = bytes, .@"align" = @intCast(@max(alignment, 1)), .relocs = relocs.items };
    }
};

/// What a pointer is when it is written down: a symbol plus an offset, or a number that points at nothing.
pub const Address = union(enum) {
    symbol: struct {
        sym: u32,
        addend: u64,
        /// Defined in this object, so reachable PC-relative.
        direct: bool,
    },
    number: u64,
};

/// The object format and architecture of a target zjit generates code for.
fn targetOf(source: *const schema.Module, diagnostic: *zrmir.Diagnostic, arena: std.mem.Allocator) codegen.Error!object.Target {
    const target = &source.target;
    const triple = target.triple;
    if (target.pointer_width != pointer_bytes * 8 or target.endian != .little) {
        return codegen.fail(diagnostic, arena, "the target `{s}` is not supported by zjit", .{triple});
    }
    const arch: object.Arch = if (std.mem.startsWith(u8, triple, "x86_64-"))
        .x86_64
    else if (std.mem.startsWith(u8, triple, "aarch64-") or std.mem.startsWith(u8, triple, "arm64-"))
        .aarch64
    else
        return codegen.fail(diagnostic, arena, "the target `{s}` is not supported by zjit", .{triple});
    // zjit follows the System V and AAPCS64 calling conventions, as Linux and macOS do: not Windows'.
    const format: object.Format = if (target.is_like_darwin)
        .macho
    else if (std.mem.find(u8, triple, "-linux") != null)
        .elf
    else
        return codegen.fail(diagnostic, arena, "the target `{s}` is not supported by zjit", .{triple});
    return .{ .format = format, .arch = arch };
}

/// A single hot body and the object writer need the same layout and symbol tables.
pub fn initUnit(
    arena: std.mem.Allocator,
    source: *const schema.Module,
    diagnostic: *zrmir.Diagnostic,
    module: *object.Module,
    refusals: ?*std.ArrayList(Refusal),
) codegen.Error!Unit {
    var unit: Unit = .{
        .arena = arena,
        .keep = arena,
        .source = source,
        .diagnostic = diagnostic,
        .module = module,
        .allocs = try arena.alloc(?u32, source.allocs.len),
        .internal = try arena.alloc(bool, source.symbols.len),
        .bodies = try arena.alloc(?*const schema.Function, source.symbols.len),
        .refusals = refusals,
    };
    @memset(unit.allocs, null);
    @memset(unit.internal, false);
    @memset(unit.bodies, null);
    for (source.functions) |*item| {
        unit.internal[item.symbol.index()] = item.linkage == .internal;
        unit.bodies[item.symbol.index()] = item;
    }
    for (source.statics) |*item| unit.internal[item.symbol.index()] = item.linkage == .internal;
    return unit;
}

/// Compiles `source` into the object file at `path` with zjit, or refuses with a diagnostic. With `refusals`, a
/// refusal does not stop the lowering: every one is appended there, and the diagnostic names the first.
pub fn compile(
    arena: std.mem.Allocator,
    io: std.Io,
    source: *const schema.Module,
    path: []const u8,
    diagnostic: *zrmir.Diagnostic,
    refusals: ?*std.ArrayList(Refusal),
) codegen.Error!void {
    const target = try targetOf(source, diagnostic, arena);
    var module: object.Module = .init(arena, target);
    var unit = try initUnit(arena, source, diagnostic, &module, refusals);

    if (source.debug) |*described| {
        const before = unit.recorded();
        if (debugOf(&unit, described)) |debug| module.debug = debug else |err| try unit.keepGoing(err, "", before);
    }
    var scratch: std.heap.ArenaAllocator = .init(item_backing);
    defer scratch.deinit();
    for (source.statics) |*item| try lowerItem(&unit, &scratch, static, item);
    for (source.functions) |*item| try lowerItem(&unit, &scratch, function, item);
    if (source.entry) |*item| {
        const before = unit.recorded();
        entry(&unit, item) catch |err| try unit.keepGoing(err, item.name, before);
    }
    for (source.allocator_shim) |*item| {
        const before = unit.recorded();
        allocatorShim(&unit, item) catch |err| try unit.keepGoing(err, item.name, before);
    }
    if (unit.refusals) |list| if (list.items.len != 0) return refuseFirst(&unit, list.items[0]);

    var write_span = times.span(.write);
    defer write_span.end();
    const bytes = module.write(arena) catch |err| return unit.objectFailed(err);
    macho_symbols.retainDefined(arena, bytes, unit.kept_by_linker.items) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const message = try std.fmt.allocPrint(arena, "cannot mark linker-kept Mach-O definitions: {s}", .{@errorName(err)});
        if (unit.reporting()) {
            try unit.record(.{ .reason = message });
            return refuseFirst(&unit, unit.refusals.?.items[0]);
        }
        return codegen.fail(diagnostic, arena, "{s}", .{message});
    };
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch |err| {
        return codegen.fail(diagnostic, arena, "cannot write {s}: {s}", .{ path, @errorName(err) });
    };
}

/// What the arena of an item gets its memory from. The arena keeps what it took for the next item, up to
/// `item_retained_bytes`, so that a module of many small functions asks for memory once and one huge function does not
/// hold on to it for the rest of the module.
const item_backing = std.heap.page_allocator;
const item_retained_bytes = 64 << 20;

/// Lowers one static or function in an arena of its own, which is reset afterwards: zjit's IR of a body and what its
/// compiler works with are garbage once the code is in the object (which copies what it keeps), and a module
/// has thousands of functions. Before that, a failure's diagnostic is copied to `keep`.
fn lowerItem(
    u: *Unit,
    scratch: *std.heap.ArenaAllocator,
    comptime lowerOne: anytype,
    item: anytype,
) codegen.Error!void {
    const before = u.recorded();
    u.arena = scratch.allocator();
    defer {
        u.arena = u.keep;
        _ = scratch.reset(.{ .retain_with_limit = item_retained_bytes });
    }
    lowerOne(u, item) catch |err| {
        if (err == error.CodegenFailed) u.diagnostic.message = try u.keep.dupe(u8, u.diagnostic.message);
        try u.keepGoing(err, u.source.symbols[item.symbol.index()].name, before);
    };
}

/// Refuses the unit for the first of its refusals, named with its place as when only the first is looked for.
fn refuseFirst(u: *const Unit, first: Refusal) codegen.Error {
    var text: std.ArrayList(u8) = .empty;
    if (first.item.len != 0) try text.print(u.arena, "`{s}`: ", .{first.item});
    if (first.at) |at| try text.print(u.arena, "bb{d}[{d}]: ", .{ at.block, at.statement });
    try text.appendSlice(u.arena, first.reason);
    u.diagnostic.message = text.items;
    return error.CodegenFailed;
}

/// The DWARF version zjit writes.
const dwarf_version = 4;

/// The compile unit of the module's line tables.
fn debugOf(u: *Unit, debug: *const schema.Debug) codegen.Error!object.Debug {
    switch (debug.level) {
        .line_directives_only => return u.unsupported("debug info of line directives alone", .{}),
        // As in the LLVM lowering, there are no variables and no types yet: every level gets the lines alone.
        .line_tables_only, .limited, .full => {},
    }
    if (debug.dwarf_version != dwarf_version) return u.unsupported("DWARF version {d}", .{debug.dwarf_version});
    try checkPath(u, debug.unit_name);
    try checkPath(u, debug.directory);
    return .{ .name = debug.unit_name, .comp_dir = debug.directory, .language = object.dwarf.lang_rust };
}

/// zjit's IR text names the file of a `loc` in quotes, up to the first space, tab or comma. A body is built without
/// that text, but the IR a failure quotes is written in it, and has to read back as what was compiled.
fn checkPath(u: *const Unit, path: []const u8) codegen.Error!void {
    if (std.mem.indexOfAny(u8, path, " \t,\"\n") != null) return u.unsupported("debug info of the file `{s}`, whose name has a space, a tab, a comma or a quote", .{path});
}

/// How a definition of this linkage is bound in the object; null for one that is not defined here at all.
fn bindingOf(u: *const Unit, linkage: schema.Linkage, name: []const u8) codegen.Error!?object.Binding {
    return switch (linkage) {
        .external => .global,
        .internal => .local,
        // Every unit that uses such an item has a copy of it, and the linker keeps one.
        .link_once_any, .link_once_odr, .weak_any, .weak_odr => .weak,
        // The definition is elsewhere; this copy is only there to be inlined.
        .available_externally => null,
        .external_weak => u.unsupported("the weak declaration `{s}`", .{name}),
    };
}

fn visibility(u: *const Unit, sym: u32, binding: object.Binding, given: schema.Visibility, name: []const u8) codegen.Error!void {
    switch (given) {
        .default => {},
        .hidden => if (binding != .local) u.module.hide(sym),
        .protected => return u.unsupported("the protected symbol `{s}`", .{name}),
    }
}

/// The sections of the loader's initializers, as rustc names them in `#[link_section]`: zjit writes these alone among
/// named sections (`object.SectionKind.init_array`).
fn isInitializerSection(format: object.Format, section: []const u8) bool {
    return switch (format) {
        .macho => std.mem.eql(u8, section, "__DATA,__mod_init_func") or std.mem.eql(u8, section, "__DATA,__mod_init_func,mod_init_funcs"),
        .elf => std.mem.eql(u8, section, ".init_array"),
    };
}

fn static(u: *Unit, item: *const schema.Static) codegen.Error!void {
    const symbol = &u.source.symbols[item.symbol.index()];
    if (symbol.kind != .static) return u.malformed("the function `{s}` is defined as a static", .{symbol.name});
    if (symbol.kind.static.thread_local) try u.dynamicTls();
    const initializer = if (item.link_section) |section| init: {
        if (!isInitializerSection(u.module.target.format, section) or symbol.kind.static.thread_local) {
            return u.unsupported("the static `{s}` in the section `{s}`", .{ symbol.name, section });
        }
        break :init true;
    } else false;
    // Only thin Apple ARM64 Mach-O has a proven symbol-level retention contract here.
    // ELF section-wide retention, TLS and missing definitions remain refused.
    // Every linker keeps the initializer sections whole, so a static there needs no retention of its own (on ELF,
    // `#[used]` asks for it).
    const keep = item.used == .linker and !initializer;
    if (keep and (u.module.target.arch != .aarch64 or u.module.target.format != .macho or symbol.kind.static.thread_local)) {
        return u.unsupported("the static `{s}` that the linker must keep", .{symbol.name});
    }
    const binding = try bindingOf(u, item.linkage, symbol.name) orelse {
        if (keep) return u.unsupported("the static `{s}` that the linker must keep without a definition", .{symbol.name});
        return;
    };
    const sym = try u.symbolOf(item.symbol);
    if (symbol.kind.static.thread_local) {
        try u.threadLocal(sym, binding, &item.init.memory, item.init.@"align");
    } else if (initializer) {
        try u.initializers(sym, binding, &item.init.memory, item.init.@"align", symbol.name);
    } else {
        try u.data(sym, binding, item.init.mutable, &item.init.memory, item.init.@"align");
    }
    try visibility(u, sym, binding, item.visibility, symbol.name);
    if (keep) try u.kept_by_linker.append(u.keep, symbol.name);
}

fn function(u: *Unit, item: *const schema.Function) codegen.Error!void {
    const symbol = &u.source.symbols[item.symbol.index()];
    const kind = switch (symbol.kind) {
        .@"fn" => |kind| kind,
        .static => return u.malformed("the static `{s}` is defined as a function", .{symbol.name}),
    };
    const attrs = &u.source.fn_attrs[kind.attrs.index()];
    if (attrs.link_section) |section| return u.unsupported("the function `{s}` in the section `{s}`", .{ symbol.name, section });
    if (attrs.alignment) |alignment| if (alignment > object.code_align) {
        return u.unsupported("the function `{s}` aligned to {d} bytes", .{ symbol.name, alignment });
    };
    const binding = try bindingOf(u, item.linkage, symbol.name) orelse return;
    const fn_abi = &u.source.fn_abis[kind.abi.index()];
    var lowered = blk: {
        var lower_span = times.span(.lower);
        defer lower_span.end();
        break :blk body.lower(u, item, fn_abi) catch |err| {
            // A report names the function apart.
            if (err == error.CodegenFailed and !u.reporting()) {
                u.diagnostic.message = try std.fmt.allocPrint(u.arena, "`{s}`: {s}", .{ symbol.name, u.diagnostic.message });
            }
            return err;
        };
    };
    defer lowered.func.deinit();
    if (lowered.rejected) |err| return compileFailed(u, err, symbol.name, .{ .func = &lowered.func });
    {
        var isel_span = times.span(.isel);
        defer isel_span.end();
        try defineFunc(u, &lowered.func, try u.symbolOf(item.symbol), binding, symbol.name);
    }
    times.addFuncs(1);
    try visibility(u, try u.symbolOf(item.symbol), binding, item.visibility, symbol.name);
}

/// Compiles the zjit IR of a function, given as text, and defines `sym` as its code. For the few functions this file
/// writes itself; a MIR body is built without text (`defineFunc`).
pub fn define(u: *Unit, text: []const u8, sym: u32, binding: object.Binding, name: []const u8) codegen.Error!void {
    var parsed = zjit.ir.parse(u.arena, text) catch |err| return compileFailed(u, err, name, .{ .text = text });
    defer parsed.deinit();
    u.module.addFunc(u.arena, &parsed, sym, binding) catch |err| return compileFailed(u, err, name, .{ .text = text });
}

/// Compiles a function and defines `sym` as its code.
fn defineFunc(u: *Unit, func: *const zjit.ir.Func, sym: u32, binding: object.Binding, name: []const u8) codegen.Error!void {
    addCompiled(u.module, u.arena, func, sym, binding) catch |err| return compileFailed(u, err, name, .{ .func = func });
}

/// `Module.addFunc` always runs the AArch64 assembler with operand validation on. That check is for
/// catching encoder bugs in zjit itself; a debug rust-analyzer build pays it on every instruction.
/// The object, unwind tables and line rows are the same as `addFunc`.
fn addCompiled(m: *object.Module, gpa: std.mem.Allocator, f: *const zjit.ir.Func, sym: u32, binding: object.Binding) !void {
    if (m.target.arch == .aarch64) {
        if (comptime @TypeOf(zjit.aarch64_compiler) != void) return addAarch64Func(m, gpa, f, sym, binding);
    }
    return m.addFunc(gpa, f, sym, binding);
}

fn addAarch64Func(m: *object.Module, gpa: std.mem.Allocator, f: *const zjit.ir.Func, sym: u32, binding: object.Binding) !void {
    for (f.blocks.items) |b| for (b.ops.items) |o| switch (o) {
        .call => |c| if (c.sym == zjit.ir.no_sym and !c.indirect) return error.AbsoluteCall,
        else => {},
    };
    if (f.hasPads()) try f.checkPads(gpa);
    var cb = zjit.CodeBuffer.init(gpa);
    defer cb.deinit();
    const UnwindPtr = @typeInfo(@FieldType(zjit.aarch64_compiler.Options, "unwind")).optional.child;
    const UnwindInfo = @typeInfo(UnwindPtr).pointer.child;
    var info: UnwindInfo = .{};
    defer info.deinit(gpa);
    const apple = m.target.format == .macho;
    _ = try zjit.aarch64_compiler.lower(gpa, f, zjit.aarch64.AssemblerT(.{ .validate = false }).init(&cb), .{
        .apple = apple,
        .unwind = &info,
        .canonical_pairs = apple,
    });
    try cb.finalize();
    const syms = try gpa.alloc(u32, f.symbols.items.len);
    defer gpa.free(syms);
    for (f.symbols.items, syms) |s, *o| o.* = try m.symbol(s.name);
    try m.addCode(sym, binding, cb.code(), cb.relocs.items, syms);
    const personality: ?u32 = if (f.personality != zjit.ir.no_sym) syms[f.personality] else null;
    try m.addUnwind(sym, @intCast(cb.code().len), &info, personality);
    if (info.lines.items.len == 0) return;
    const first: u32 = @intCast(m.line_rows.items.len);
    const file_of = try gpa.alloc(?u32, f.files.items.len);
    defer gpa.free(file_of);
    @memset(file_of, null);
    try m.line_rows.ensureUnusedCapacity(m.gpa, info.lines.items.len);
    for (info.lines.items) |l| {
        var row = l;
        row.file = file_of[l.file] orelse found: {
            const index = try debugFileIndex(m, f.files.items[l.file]);
            file_of[l.file] = index;
            break :found index;
        };
        m.line_rows.appendAssumeCapacity(row);
    }
    try m.line_funcs.append(m.gpa, .{ .sym = sym, .size = @intCast(cb.code().len), .first = first, .len = @intCast(info.lines.items.len) });
}

fn debugFileIndex(m: *object.Module, name: []const u8) object.Error!u32 {
    if (m.files_by_name.get(name)) |i| return i;
    const own = try m.gpa.dupe(u8, name);
    errdefer m.gpa.free(own);
    const i: u32 = @intCast(m.files.items.len);
    try m.files.append(m.gpa, own);
    errdefer _ = m.files.pop();
    try m.files_by_name.put(m.gpa, own, i);
    return i;
}

/// The IR a failure quotes: the text it was read from, or the function that was built without any, which is written
/// out only then.
const Quoted = union(enum) {
    text: []const u8,
    func: *const zjit.ir.Func,

    fn print(q: Quoted, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        switch (q) {
            .text => |written| return written,
            .func => |func| {
                var out: std.ArrayList(u8) = .empty;
                try func.print(arena, &out);
                return out.items;
            },
        }
    }
};

fn compileFailed(u: *const Unit, err: anyerror, name: []const u8, quoted: Quoted) codegen.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    // A report names the function apart, and quotes the IR as its snippet.
    const named = if (u.reporting()) "" else try std.fmt.allocPrint(u.arena, "`{s}`: ", .{name});
    // Limits of zjit's ABI support come back from its compilers; anything else is a bug in the IR made here.
    switch (err) {
        error.TooManyArgs, error.TooManyParams => return u.unsupported("{s}a call or a signature with more arguments than zjit takes", .{named}),
        // A register live into a landing pad: the unwinder restores only the callee-saved ones.
        error.PadLiveIn => return u.unsupported("{s}a value kept in a register across a call that unwinds into a landing pad", .{named}),
        else => {},
    }
    if (u.reporting()) {
        u.diagnostic.message = try std.fmt.allocPrint(u.arena, "zjit rejected the IR ({s}), which is a bug in zrust-codegen", .{@errorName(err)});
        try u.record(.{ .item = name, .reason = u.diagnostic.message, .snippet = try snippetOf(u.arena, try quoted.print(u.arena)) });
        return error.CodegenFailed;
    }
    return codegen.fail(u.diagnostic, u.arena, "zjit rejected the IR of `{s}` ({s}), which is a bug in zrust-codegen:\n{s}", .{ name, @errorName(err), try quoted.print(u.arena) });
}

/// Defines the function the system starts the program with: `int main(int argc, char **argv)`, which hands the Rust
/// `main` to the `start` lang item and returns what that returns (`shims.entry` for LLVM).
fn entry(u: *Unit, item: *const schema.Entry) codegen.Error!void {
    const sym = try u.named(item.name);
    if (u.module.symbols.items[sym].section != null) {
        return codegen.fail(u.diagnostic, u.arena, "the program defines `{s}`, the name of its entry point, itself", .{item.name});
    }
    const start = try u.abiOf(item.start);
    if (start.args.len != entry_args or start.c_variadic) return u.malformed("the `start` function takes {d} arguments", .{start.args.len});
    for (start.args) |*arg| if (arg.mode != .direct) return u.unsupported("a `start` function that takes a value in memory", .{});
    if (u.source.target.c_int_width != c_int_bits) return u.unsupported("a C `int` of {d} bits", .{u.source.target.c_int_width});
    const main_fn = try u.symbolOf(item.main);
    const start_fn = try u.symbolOf(item.start);
    const main_name = u.module.symbols.items[main_fn].name;
    const start_name = u.module.symbols.items[start_fn].name;
    // `argc` is an `int`: the upper half of its register is not part of it.
    const text = try std.fmt.allocPrint(u.arena,
        \\func main 2
        \\slot 4 4
        \\e:
        \\  v2 = slot 0
        \\  store.i32 v2 0 v0
        \\  v3 = load.s32 v2 0
        \\  v4 = addr{s} @{s}
        \\  v5 = const {d}
        \\  v6 = call @{s} v4 v3 v1 v5
        \\  ret v6
        \\
    , .{ if (u.internal[item.main.index()]) ".direct" else "", main_name, item.sigpipe, start_name });
    try define(u, text, sym, .global, item.name);
    try visibility(u, sym, .global, u.source.default_visibility, item.name);
}

/// The arguments of the `start` lang item: the Rust `main`, `argc`, `argv` and what to do about `SIGPIPE`.
const entry_args = 4;
/// The width of a C `int` on every target zjit supports.
const c_int_bits = 32;

/// Defines one function the allocator is called through (`shims.allocator` for LLVM): it passes its arguments on to
/// the allocator that is linked in, or only returns where there is nothing to pass on.
fn allocatorShim(u: *Unit, item: *const schema.AllocatorShim) codegen.Error!void {
    const sym = try u.named(item.name);
    var text: std.ArrayList(u8) = .empty;
    try text.print(u.arena, "func f {d}\ne:\n", .{item.params.len});
    if (item.forwards_to) |target| {
        _ = try u.named(target);
        try text.print(u.arena, "  v{d} = call @{s}", .{ item.params.len, target });
        for (0..item.params.len) |index| try text.print(u.arena, " v{d}", .{index});
        try text.print(u.arena, "\n  ret v{d}\n", .{item.params.len});
    } else {
        try text.print(u.arena, "  v{d} = const 0\n  ret v{d}\n", .{ item.params.len, item.params.len });
    }
    try define(u, text.items, sym, .global, item.name);
    try visibility(u, sym, .global, u.source.default_visibility, item.name);
}
