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

/// The pointer width zjit generates code for.
pub const pointer_bytes = 8;

/// Everything the lowering of one module shares.
pub const Unit = struct {
    arena: std.mem.Allocator,
    source: *const schema.Module,
    diagnostic: *zrmir.Diagnostic,
    module: *object.Module,
    /// By allocation: its object symbol, once something points at it.
    allocs: []?u32,
    /// By symbol: whether the unit defines it with internal linkage, so that it is reached PC-relative rather than
    /// through the global offset table.
    internal: []bool,
    /// How many constants have been given memory of their own, to name the next one.
    constants: u32 = 0,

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
        // zjit's IR text separates by white space and comments with `#`; rustc's symbol names have neither.
        if (std.mem.findAny(u8, name, " \t\r\n#") != null) return u.unsupported("the symbol name `{s}`", .{name});
        return u.module.symbol(name) catch |err| u.objectFailed(err);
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

/// Compiles `source` into the object file at `path` with zjit, or refuses with a diagnostic.
pub fn compile(
    arena: std.mem.Allocator,
    io: std.Io,
    source: *const schema.Module,
    path: []const u8,
    diagnostic: *zrmir.Diagnostic,
) codegen.Error!void {
    const target = try targetOf(source, diagnostic, arena);
    var module: object.Module = .init(arena, target);
    var unit: Unit = .{
        .arena = arena,
        .source = source,
        .diagnostic = diagnostic,
        .module = &module,
        .allocs = try arena.alloc(?u32, source.allocs.len),
        .internal = try arena.alloc(bool, source.symbols.len),
    };
    @memset(unit.allocs, null);
    @memset(unit.internal, false);
    for (source.functions) |*item| unit.internal[item.symbol.index()] = item.linkage == .internal;
    for (source.statics) |*item| unit.internal[item.symbol.index()] = item.linkage == .internal;

    if (source.debug) |*described| module.debug = try debugOf(&unit, described);
    for (source.statics) |*item| try static(&unit, item);
    for (source.functions) |*item| try function(&unit, item);
    if (source.entry) |*item| try entry(&unit, item);
    for (source.allocator_shim) |*item| try allocatorShim(&unit, item);

    const bytes = module.write(arena) catch |err| return unit.objectFailed(err);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes }) catch |err| {
        return codegen.fail(diagnostic, arena, "cannot write {s}: {s}", .{ path, @errorName(err) });
    };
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

/// zjit's `loc` names a file in quotes, up to the first space, tab or comma.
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

fn static(u: *Unit, item: *const schema.Static) codegen.Error!void {
    const symbol = &u.source.symbols[item.symbol.index()];
    if (symbol.kind != .static) return u.malformed("the function `{s}` is defined as a static", .{symbol.name});
    if (symbol.kind.static.thread_local) try u.dynamicTls();
    if (item.link_section) |section| return u.unsupported("the static `{s}` in the section `{s}`", .{ symbol.name, section });
    // The linker could drop it: everything zjit defines shares a section, which `used` cannot keep apart.
    if (item.used == .linker) return u.unsupported("the static `{s}` that the linker must keep", .{symbol.name});
    const binding = try bindingOf(u, item.linkage, symbol.name) orelse return;
    const sym = try u.symbolOf(item.symbol);
    if (symbol.kind.static.thread_local) {
        try u.threadLocal(sym, binding, &item.init.memory, item.init.@"align");
    } else {
        try u.data(sym, binding, item.init.mutable, &item.init.memory, item.init.@"align");
    }
    try visibility(u, sym, binding, item.visibility, symbol.name);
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
    const text = body.lower(u, item, fn_abi) catch |err| {
        if (err == error.CodegenFailed) {
            u.diagnostic.message = try std.fmt.allocPrint(u.arena, "`{s}`: {s}", .{ symbol.name, u.diagnostic.message });
        }
        return err;
    };
    try define(u, text, try u.symbolOf(item.symbol), binding, symbol.name);
    try visibility(u, try u.symbolOf(item.symbol), binding, item.visibility, symbol.name);
}

/// Compiles the zjit IR of a function and defines `sym` as its code.
pub fn define(u: *Unit, text: []const u8, sym: u32, binding: object.Binding, name: []const u8) codegen.Error!void {
    var parsed = zjit.ir.parse(u.arena, text) catch |err| return compileFailed(u, err, name, text);
    defer parsed.deinit();
    u.module.addFunc(u.arena, &parsed, sym, binding) catch |err| return compileFailed(u, err, name, text);
}

fn compileFailed(u: *const Unit, err: anyerror, name: []const u8, text: []const u8) codegen.Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    // Limits of zjit's ABI support come back from its compilers; anything else is a bug in the IR made here.
    return switch (err) {
        error.TooManyArgs, error.TooManyParams => u.unsupported("`{s}`: a call or a signature with more arguments than zjit takes", .{name}),
        // A register live into a landing pad: the unwinder restores only the callee-saved ones.
        error.PadLiveIn => u.unsupported("`{s}`: a value kept in a register across a call that unwinds into a landing pad", .{name}),
        else => codegen.fail(u.diagnostic, u.arena, "zjit rejected the IR of `{s}` ({s}), which is a bug in zrust-codegen:\n{s}", .{ name, @errorName(err), text }),
    };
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
