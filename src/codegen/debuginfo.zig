//! Debug info: which line of the source every instruction comes from, as the metadata LLVM writes DWARF line tables
//! from.
//!
//! There are no variables and no types in it yet. A function is described by its name and its place only, and the
//! blocks inside a function are not told apart: an instruction belongs to the function it was written in, and to
//! the chain of calls that function was inlined through.

const std = @import("std");
const llvm = @import("llvm_c");

const codegen = @import("../codegen.zig");
const zrmir = @import("../zrmir.zig");
const schema = zrmir.schema;
const Lowering = @import("module.zig").Lowering;

/// The debug info of a module. A module without debug info has none of this.
pub const Unit = struct {
    builder: llvm.LLVMDIBuilderRef,
    /// The type of every function: without types, a function takes nothing and gives nothing.
    fn_type: llvm.LLVMMetadataRef,
    /// By file, once something is in it.
    files: []llvm.LLVMMetadataRef,
    /// By namespace, once something is in it.
    namespaces: []llvm.LLVMMetadataRef,
    /// By subprogram, once the function is defined here or inlined into a function that is.
    subprograms: []llvm.LLVMMetadataRef,

    pub fn init(l: *const Lowering, debug: *const schema.Debug) codegen.Error!Unit {
        const source = l.source;
        const kind = switch (debug.level) {
            // A unit that is only to place the lines of an assembly listing: LLVM's C API has no way to ask for one,
            // and line tables in its stead would be debug info nobody asked for.
            .line_directives_only => return l.unsupported("debug info of line directives alone", .{}),
            .line_tables_only => llvm.LLVMDWARFEmissionLineTablesOnly,
            .limited, .full => llvm.LLVMDWARFEmissionFull,
        };
        const builder = llvm.LLVMCreateDIBuilder(l.module);
        const unit_file = llvm.LLVMDIBuilderCreateFile(
            builder,
            debug.unit_name.ptr,
            debug.unit_name.len,
            debug.directory.ptr,
            debug.directory.len,
        );
        _ = llvm.LLVMDIBuilderCreateCompileUnit(
            builder,
            llvm.LLVMDWARFSourceLanguageRust,
            unit_file,
            debug.producer.ptr,
            debug.producer.len,
            @intFromBool(source.opt_level != .none),
            "",
            0,
            0,
            "",
            0,
            @intCast(kind),
            0,
            @intFromBool(debug.split_inlining),
            0,
            "",
            0,
            "",
            0,
        );

        const files = try l.arena.alloc(llvm.LLVMMetadataRef, source.files.len);
        @memset(files, null);
        const namespaces = try l.arena.alloc(llvm.LLVMMetadataRef, source.namespaces.len);
        @memset(namespaces, null);
        const subprograms = try l.arena.alloc(llvm.LLVMMetadataRef, source.subprograms.len);
        @memset(subprograms, null);
        return .{
            .builder = builder,
            .fn_type = llvm.LLVMDIBuilderCreateSubroutineType(builder, null, null, 0, llvm.LLVMDIFlagZero),
            .files = files,
            .namespaces = namespaces,
            .subprograms = subprograms,
        };
    }

    /// Ends the debug info. LLVM's builder leaves the compile unit unfinished until it is told that nothing more
    /// comes, and a module with an unfinished one is not valid.
    pub fn deinit(u: *Unit) void {
        llvm.LLVMDIBuilderFinalize(u.builder);
        llvm.LLVMDisposeDIBuilder(u.builder);
    }

    fn file(u: *Unit, l: *const Lowering, id: schema.FileId) llvm.LLVMMetadataRef {
        const known = &u.files[id.index()];
        if (known.*) |built| return built;

        const item = &l.source.files[id.index()];
        const name = item.name;
        const directory = item.directory;
        const built = if (item.hash) |hash|
            llvm.LLVMDIBuilderCreateFileWithChecksum(
                u.builder,
                name.ptr,
                name.len,
                directory.ptr,
                directory.len,
                switch (hash.kind) {
                    .md5 => llvm.CSK_MD5,
                    .sha1 => llvm.CSK_SHA1,
                    .sha256 => llvm.CSK_SHA256,
                },
                hash.value.ptr,
                hash.value.len,
                null,
                0,
            )
        else
            llvm.LLVMDIBuilderCreateFile(u.builder, name.ptr, name.len, directory.ptr, directory.len);
        known.* = built;
        return built;
    }

    fn namespace(u: *Unit, l: *const Lowering, id: schema.NamespaceId) llvm.LLVMMetadataRef {
        const known = &u.namespaces[id.index()];
        if (known.*) |built| return built;

        const item = &l.source.namespaces[id.index()];
        // The validator has checked that a parent comes before its children, so this ends.
        const parent = if (item.parent) |parent| u.namespace(l, parent) else null;
        const built = llvm.LLVMDIBuilderCreateNameSpace(u.builder, parent, item.name.ptr, item.name.len, 0);
        known.* = built;
        return built;
    }

    /// The description of a function. A function defined here and its copies inlined elsewhere share one, as they
    /// do once LLVM has inlined a call itself.
    fn subprogram(u: *Unit, l: *const Lowering, id: schema.SubprogramId) llvm.LLVMMetadataRef {
        const known = &u.subprograms[id.index()];
        if (known.*) |built| return built;

        const item = &l.source.subprograms[id.index()];
        const span = &l.source.spans[item.span.index()];
        // The name a linker knows the function by says nothing new where it is the name the source has for it.
        const mangled = zrmir.linkageName(l.source, item);
        const linkage_name = if (std.mem.eql(u8, item.name, mangled)) "" else mangled;
        const flags = llvm.LLVMDIFlagPrototyped | if (item.no_return) llvm.LLVMDIFlagNoReturn else llvm.LLVMDIFlagZero;
        const built = llvm.LLVMDIBuilderCreateFunction(
            u.builder,
            u.namespace(l, item.namespace),
            item.name.ptr,
            item.name.len,
            linkage_name.ptr,
            linkage_name.len,
            u.file(l, span.file),
            span.start_line,
            u.fn_type,
            @intFromBool(item.local_to_unit),
            1,
            span.start_line,
            @intCast(flags),
            @intFromBool(l.source.opt_level != .none),
        );
        known.* = built;
        return built;
    }
};

/// Where the code of one scope of a body comes from.
const Scope = struct {
    /// The function the code was written in: the one being lowered, or one inlined into it.
    subprogram: llvm.LLVMMetadataRef,
    /// The file that function is in.
    file: schema.FileId,
    /// Where the call that was inlined stands, for the code of an inlined function.
    inlined_at: llvm.LLVMMetadataRef,
};

/// The debug info of one function being lowered.
pub const Body = struct {
    unit: *Unit,
    /// By scope of the body.
    scopes: []const Scope,

    /// Describes `value`, the function `body` is lowered into.
    pub fn init(
        l: *const Lowering,
        unit: *Unit,
        value: llvm.LLVMValueRef,
        id: schema.SubprogramId,
        body: *const schema.Body,
    ) codegen.Error!Body {
        const described = unit.subprogram(l, id);
        llvm.LLVMSetSubprogram(value, described);

        const scopes = try l.arena.alloc(Scope, body.scopes.len);
        for (body.scopes, scopes) |*item, *scope| {
            // The validator has checked that only the first scope has no parent, and that a parent comes first.
            const parent = if (item.parent) |parent| scopes[parent.index()] else {
                scope.* = .{ .subprogram = described, .file = fileOf(l, id), .inlined_at = null };
                continue;
            };
            scope.* = if (item.inlined) |inlined| .{
                .subprogram = unit.subprogram(l, inlined.callee),
                .file = fileOf(l, inlined.callee),
                .inlined_at = locationIn(l, unit, parent, inlined.call_site),
            } else parent;
        }
        return .{ .unit = unit, .scopes = scopes };
    }

    /// Where a statement or a terminator of the body is in the source.
    pub fn location(b: *const Body, l: *const Lowering, span: schema.SpanId, scope: schema.ScopeId) llvm.LLVMMetadataRef {
        return locationIn(l, b.unit, b.scopes[scope.index()], span);
    }

    /// The same for code that no scope of the body is written in.
    pub fn outermost(b: *const Body, l: *const Lowering, span: schema.SpanId) llvm.LLVMMetadataRef {
        // The validator has checked that a body has scopes where the module has debug info.
        return locationIn(l, b.unit, b.scopes[0], span);
    }
};

fn fileOf(l: *const Lowering, id: schema.SubprogramId) schema.FileId {
    return l.source.spans[l.source.subprograms[id.index()].span.index()].file;
}

fn locationIn(l: *const Lowering, unit: *Unit, scope: Scope, id: schema.SpanId) llvm.LLVMMetadataRef {
    const span = &l.source.spans[id.index()];
    // A line table takes the file of a line from the function, so code that a macro or an `include!` brought in
    // from another file has to say so. Line 0 is no line of any file.
    const in = if (span.start_line != 0 and span.file != scope.file)
        llvm.LLVMDIBuilderCreateLexicalBlockFile(unit.builder, scope.subprogram, unit.file(l, span.file), 0)
    else
        scope.subprogram;
    return llvm.LLVMDIBuilderCreateDebugLocation(l.context, span.start_line, span.start_col, in, scope.inlined_at);
}
