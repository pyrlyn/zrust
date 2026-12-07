const std = @import("std");
const testing = std.testing;

const zrmir = @import("../zrmir.zig");

/// The smallest module with one of everything a reference can point at: `fn f() {}`.
const minimal =
    \\{"magic":"ZRMIR","version":12,"crate_name":"t","cgu_name":"t.0",
++
    \\"target":{"triple":"aarch64-apple-darwin","llvm_target":"arm64-apple-macosx11.0.0","data_layout":"e","cpu":"generic","features":"","relocation_model":"pic","tls_model":"general_dynamic","pointer_width":64,"c_int_width":32,"endian":"little","is_like_darwin":true},
++
    \\"panic_strategy":"abort","eh_personality":null,"opt_level":"none","overflow_checks":false,"default_visibility":"default","unwind_tables":"async","frame_pointer":"non_leaf","stack_probes":{"inline":{}},"no_redzone":false,"needs_plt":true,"all_executable":true,"direct_access_external_data":null,"debug":null,"files":[{"name":"t.rs","directory":"","hash":null}],
++
    \\"spans":[{"file":0,"start_line":1,"start_col":1,"end_line":1,"end_col":2}],"namespaces":[],"subprograms":[],
++
    \\"types":[{"name":"()","layout":0,"kind":{"tuple":{"fields":[]}}}],
++
    \\"layouts":[{"size":0,"align":1,"uninhabited":false,"repr":{"aggregate":{"sized":true}},"fields":{"arbitrary":{"offsets":[]}},"variants":{"single":{"index":0}}}],
++
    \\"fn_abis":[{"conv":"rust","c_variadic":false,"fixed_count":0,"can_unwind":false,"args":[],"ret":{"ty":0,"layout":0,"mode":{"ignore":{}}}}],
++
    \\"fn_attrs":[{"inline":"none","requires_inline":false,"optimize":"default","flags":[],"alloc_zeroed_variant":null,"target_features":[],"alignment":null,"link_section":null}],
++
    \\"allocs":[{"memory":{"align":1,"mutable":false,"memory":{"bytes":"00__","relocs":[]}}}],
++
    \\"symbols":[{"name":"f","kind":{"fn":{"abi":0,"attrs":0}}}],
++
    \\"functions":[{"symbol":0,"linkage":"external","visibility":"default","track_caller":false,"subprogram":null,
++
    \\"body":{"span":0,"arg_count":0,"spread_arg":null,"locals":[{"ty":0}],"scopes":[],
++
    \\"blocks":[{"cleanup":false,"statements":[],"terminator":{"span":0,"scope":null,"kind":{"return":{}}}}]}}],
++
    \\"statics":[],"entry":null,"allocator_shim":[]}
;

fn expectRejected(needle: []const u8, replacement: []const u8, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(std.mem.find(u8, minimal, needle) != null);
    const input = try std.mem.replaceOwned(u8, arena, minimal, needle, replacement);

    var diagnostic: zrmir.Diagnostic = .{};
    try testing.expectError(error.Malformed, zrmir.check(arena, input, &diagnostic));
    if (std.mem.find(u8, diagnostic.message, message) == null) {
        std.debug.print("expected `{s}` in the message `{s}`\n", .{ message, diagnostic.message });
        return error.TestExpectedEqual;
    }
}

test "a minimal module passes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();

    var diagnostic: zrmir.Diagnostic = .{};
    const module = zrmir.check(arena_state.allocator(), minimal, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message});
        return err;
    };
    try testing.expectEqualStrings("f", module.symbols[module.functions[0].symbol.index()].name);
}

test "another format or version is named as such" {
    try expectRejected("\"magic\":\"ZRMIR\"", "\"magic\":\"ELF\"", "not a ZRMIR module: the magic is \"ELF\"");
    try expectRejected("\"version\":12", "\"version\":1", "ZRMIR version 1 is not supported");
    try expectRejected("{\"magic\"", "[{\"magic\"", "not a ZRMIR module");
}

test "an unknown tag or field is an error with its place" {
    try expectRejected("{\"return\":{}}", "{\"yield\":{}}", "unknown field or tag, near `");
    try expectRejected("\"arg_count\":0", "\"arg_count\":0,\"extra\":0", "unknown field or tag");
    try expectRejected("\"conv\":\"rust\"", "\"conv\":\"fortran\"", "unknown enum value");
    try expectRejected("\"track_caller\":false,", "", "a required field is missing");
    try expectRejected("\"arg_count\":0", "\"arg_count\":0,\"arg_count\":0", "duplicate field");
}

test "a dangling id is an error with its path" {
    try expectRejected(
        "\"locals\":[{\"ty\":0}]",
        "\"locals\":[{\"ty\":7}]",
        "functions[0].body.locals[0].ty: id 7 is out of range: `types` has 1 entries",
    );
    try expectRejected("\"kind\":{\"return\":{}}", "\"kind\":{\"goto\":{\"target\":1}}", "`blocks` has 1 entries");
    try expectRejected("\"kind\":{\"return\":{}}", "\"kind\":{\"abort\":{\"panic\":4}}", "`symbols` has 1 entries");
    try expectRejected("\"abi\":0,\"attrs\":0", "\"abi\":0,\"attrs\":2", "`fn_attrs` has 1 entries");
    try expectRejected("\"entry\":null", "\"entry\":{\"name\":\"main\",\"main\":3,\"start\":0,\"sigpipe\":0}", "entry: id 3 is out of range");
    try expectRejected("\"entry\":null", "\"entry\":{\"name\":\"main\",\"main\":0,\"start\":3,\"sigpipe\":0}", "entry: id 3 is out of range");
    try expectRejected("\"c_int_width\":32", "\"c_int_width\":8", "a C `int` of 8 bits is not supported");
}

test "memory is checked" {
    try expectRejected("\"bytes\":\"00__\"", "\"bytes\":\"00_\"", "odd number of characters");
    try expectRejected("\"bytes\":\"00__\"", "\"bytes\":\"0G__\"", "neither a hex byte nor `__`");
    try expectRejected("\"relocs\":[]", "\"relocs\":[{\"offset\":0,\"alloc\":0}]", "does not fit into 2 bytes");
}

test "layouts and constants are checked" {
    try expectRejected("\"align\":1,\"uninhabited\"", "\"align\":3,\"uninhabited\"", "an alignment of 3 bytes is not a power of two");
    try expectRejected("\"alignment\":null", "\"alignment\":12", "a function aligned to 12 bytes");
    try expectRejected(
        "\"statements\":[]",
        "\"statements\":[{\"span\":0,\"scope\":null,\"kind\":{\"assume\":{\"constant\":{\"ty\":0,\"value\":{\"memory\":{\"bytes\":\"00\",\"relocs\":[]}}}}}}]",
        "a constant of 1 bytes for a type of 0 bytes",
    );
}

/// The types of the minimal module with a `#[repr(simd)]` struct after them, whose lanes are of type `element`.
fn simdOf(comptime element: []const u8, comptime count: []const u8) []const u8 {
    return "\"kind\":{\"tuple\":{\"fields\":[]}}},{\"name\":\"V\",\"layout\":0,\"kind\":{\"adt\":{\"name\":\"V\",\"kind\":\"struct\",\"variants\":[],\"pack\":null," ++
        "\"simd\":{\"element\":" ++ element ++ ",\"count\":" ++ count ++ "}}}}]";
}

test "the lanes of a SIMD type are checked" {
    const unit = "\"kind\":{\"tuple\":{\"fields\":[]}}}]";
    try expectRejected(unit, simdOf("0", "3"), "types[1]: a SIMD type whose lanes are not scalars");
    try expectRejected(unit, simdOf("2", "3"), "id 2 is out of range: `types` has 2 entries");
}

fn debugOf(comptime dwarf_version: []const u8) []const u8 {
    return "\"debug\":{\"level\":\"full\",\"dwarf_version\":" ++ dwarf_version ++
        ",\"producer\":\"p\",\"unit_name\":\"u\",\"directory\":\"d\",\"split_inlining\":false}";
}

test "debug info is checked" {
    const unnamed = "functions[0]: a module with debug info has a function without a subprogram";
    try expectRejected("\"debug\":null", debugOf("4"), unnamed);
    try expectRejected("\"debug\":null", debugOf("6"), "DWARF version 6 is not supported");
    try expectRejected("\"subprogram\":null", "\"subprogram\":0", "id 0 is out of range: `subprograms` has 0 entries");
    try expectRejected("\"hash\":null", "\"hash\":{\"kind\":\"md5\",\"value\":\"00\"}", "files[0]: a `md5` checksum of 2 characters");
    try expectRejected(
        "\"namespaces\":[]",
        "\"namespaces\":[{\"name\":\"a\",\"parent\":null},{\"name\":\"b\",\"parent\":1}]",
        "namespaces[1]: the parent 1 does not come before the namespace",
    );
    try expectRejected("\"scope\":null", "\"scope\":0", "id 0 is out of range: `scopes` has 0 entries");
    try expectRejected(
        "\"scopes\":[]",
        "\"scopes\":[{\"span\":0,\"parent\":null,\"inlined\":null},{\"span\":0,\"parent\":1,\"inlined\":null}]",
        "scope 1 does not come after its parent 1",
    );
}

fn expectCallRejected(comptime callee: []const u8, comptime abi: []const u8, message: []const u8) !void {
    try expectRejected(
        "\"kind\":{\"return\":{}}",
        "\"kind\":{\"call\":{\"func\":{\"constant\":{\"ty\":0,\"value\":{\"zero_sized\":{}}}},\"callee\":" ++ callee ++
            ",\"abi\":" ++ abi ++ ",\"rust_call\":false,\"fn_span\":0,\"caller_location\":null,\"args\":[]," ++
            "\"destination\":{\"local\":0,\"projection\":[]},\"target\":null,\"unwind\":{\"unreachable\":{}}}}",
        message,
    );
}

test "a call has an ABI unless LLVM defines it" {
    const message = "a call has an `abi` exactly when it does not call an LLVM intrinsic";
    try expectCallRejected("{\"llvm_intrinsic\":{\"name\":\"llvm.trap\"}}", "0", message);
    try expectCallRejected("{\"indirect\":{}}", "null", message);
    try expectCallRejected("{\"llvm_intrinsic\":{\"name\":\"trap\"}}", "null", "`trap` is not the name of an LLVM intrinsic");
    try expectCallRejected("{\"direct\":{\"symbol\":4}}", "0", "id 4 is out of range");
    const of_type = "{\"intrinsic\":{\"name\":\"size_of_val\",\"generic_args\":[{\"lifetime\":{}},{\"type\":{\"ty\":4}}],\"fallback\":null}}";
    try expectCallRejected(of_type, "0", "id 4 is out of range");
}

test "only the canonical form is accepted" {
    try expectRejected("\"version\":12", "\"version\": 12", "the file is not canonical");
    try expectRejected("\"endian\":\"little\"", "\"endian\":0", "the file is not canonical");
    try expectRejected("\"arg_count\":0,\"spread_arg\":null", "\"spread_arg\":null,\"arg_count\":0", "the file is not canonical");
}

test "a build reads a module that is not canonical; only a check refuses it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const spaced = try std.mem.replaceOwned(u8, arena, minimal, "\"version\":12", "\"version\": 12");
    var diagnostic: zrmir.Diagnostic = .{};
    const module = try zrmir.load(arena, spaced, &diagnostic);
    try testing.expectEqualStrings("t", module.crate_name);
    try testing.expectError(error.Malformed, zrmir.check(arena, spaced, &diagnostic));

    // What a build still refuses: a dangling reference is not a matter of form.
    const dangling = try std.mem.replaceOwned(u8, arena, minimal, "\"locals\":[{\"ty\":0}]", "\"locals\":[{\"ty\":7}]");
    try testing.expectError(error.Malformed, zrmir.load(arena, dangling, &diagnostic));
}

test "the header of a canonical file is read from its start" {
    const header = zrmir.codec.canonicalHeader(minimal) orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("ZRMIR", header.magic);
    try testing.expectEqual(@as(u32, 12), header.version);

    const other = zrmir.codec.canonicalHeader("{\"magic\":\"ELF\",\"version\":12}") orelse return error.TestExpectedEqual;
    try testing.expectEqualStrings("ELF", other.magic);
    try testing.expectEqual(@as(u32, 12), other.version);

    // Any other start is left to the parser, which reads the header wherever it is.
    for ([_][]const u8{
        "{\"version\":12,\"magic\":\"ZRMIR\"}",
        "{\"magic\":\"ZRMIR\",\"version\": 12,",
        "{\"magic\":\"ZR\\u004dIR\",\"version\":12,",
        "{\"magic\":\"ZRMIR\",\"version\":12.0,",
        "{\"magic\":\"ZRMIR\",\"version\":-9,",
        "{\"magic\":\"ZRMIR\",\"version\":99999999999,",
        "{\"magic\":\"ZRMIR\",\"version\":12",
        "{\"magic\":\"ZRMIR",
        " {\"magic\":\"ZRMIR\",\"version\":12,",
    }) |start| try testing.expect(zrmir.codec.canonicalHeader(start) == null);
}

test "the version of a file that is not canonical is still named" {
    try expectRejected("\"version\":12", "\"version\": 1", "ZRMIR version 1 is not supported");
    try expectRejected("{\"magic\":\"ZRMIR\",", "{ \"magic\":\"ELF\",", "not a ZRMIR module: the magic is \"ELF\"");
}

/// `minimal` with debug information of two functions: `f`, which is its symbol, and one inlined from elsewhere.
fn withSubprograms(arena: std.mem.Allocator, first: []const u8) ![]const u8 {
    const subprograms = try std.fmt.allocPrint(
        arena,
        "\"namespaces\":[{{\"name\":\"t\",\"parent\":null}}],\"subprograms\":[" ++
            "{{\"name\":\"f\",\"linkage_name\":{s},\"namespace\":0,\"span\":0,\"local_to_unit\":false,\"no_return\":false,\"main\":false}}," ++
            "{{\"name\":\"g\",\"linkage_name\":{{\"text\":{{\"name\":\"_g\"}}}},\"namespace\":0,\"span\":0,\"local_to_unit\":true,\"no_return\":false,\"main\":false}}]",
        .{first},
    );
    return std.mem.replaceOwned(u8, arena, minimal, "\"namespaces\":[],\"subprograms\":[]", subprograms);
}

test "a subprogram takes its linkage name from a symbol or spells it out" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostic: zrmir.Diagnostic = .{};
    const input = try withSubprograms(arena, "{\"symbol\":{\"id\":0}}");
    const module = zrmir.check(arena, input, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message});
        return err;
    };
    try testing.expectEqualStrings("f", zrmir.linkageName(&module, &module.subprograms[0]));
    try testing.expectEqualStrings("_g", zrmir.linkageName(&module, &module.subprograms[1]));

    // Both forms survive the binary form.
    const decoded = try zrmir.check(arena, try zrmir.binary.encode(arena, &module), &diagnostic);
    try testing.expectEqualStrings(input, try zrmir.codec.encode(arena, &decoded));

    try testing.expectError(error.Malformed, zrmir.check(arena, try withSubprograms(arena, "{\"symbol\":{\"id\":5}}"), &diagnostic));
    try testing.expectEqualStrings("subprograms[0].linkage_name.symbol.id: id 5 is out of range: `symbols` has 1 entries", diagnostic.message);
    try testing.expectError(error.Malformed, zrmir.check(arena, try withSubprograms(arena, "\"f\""), &diagnostic));
}

test "a type the module does not name is reported by its id" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostic: zrmir.Diagnostic = .{};
    const named = try zrmir.check(arena, minimal, &diagnostic);
    const unit = named.functions[0].body.locals[0].ty;
    try testing.expectEqualStrings("`()`", try std.fmt.allocPrint(arena, "`{f}`", .{zrmir.TypeLabel.of(&named, unit)}));

    const input = try std.mem.replaceOwned(u8, arena, minimal, "\"name\":\"()\"", "\"name\":null");
    const unnamed = try zrmir.check(arena, input, &diagnostic);
    try testing.expectEqualStrings("`<<zrust-type 0>>`", try std.fmt.allocPrint(arena, "`{f}`", .{zrmir.TypeLabel.of(&unnamed, unit)}));

    // The binary form says that a name is absent, and gives the module back.
    const decoded = try zrmir.check(arena, try zrmir.binary.encode(arena, &unnamed), &diagnostic);
    try testing.expectEqual(@as(?[]const u8, null), decoded.types[0].name);
    try testing.expectEqualStrings(input, try zrmir.codec.encode(arena, &decoded));
}

test "the binary form gives back the module the JSON has" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostic: zrmir.Diagnostic = .{};
    const module = try zrmir.check(arena, minimal, &diagnostic);
    const bin = try zrmir.binary.encode(arena, &module);
    try testing.expect(zrmir.binary.isBinary(bin));
    const decoded = zrmir.check(arena, bin, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message});
        return err;
    };
    // Written as JSON again, the module read from its binary form is the input byte for byte.
    try testing.expectEqualStrings(minimal, try zrmir.codec.encode(arena, &decoded));
}

test "the optimization level of a binary module is read from its start" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostic: zrmir.Diagnostic = .{};
    const module = try zrmir.check(arena, minimal, &diagnostic);
    const bin = try zrmir.binary.encode(arena, &module);
    try testing.expectEqual(zrmir.schema.OptLevel.none, zrmir.binary.optLevel(arena, bin).?);

    var optimized = module;
    optimized.opt_level = .aggressive;
    const optimized_bin = try zrmir.binary.encode(arena, &optimized);
    try testing.expectEqual(zrmir.schema.OptLevel.aggressive, zrmir.binary.optLevel(arena, optimized_bin).?);
    // Nothing after the level is read: what follows it may be anything, and decoding the module says so.
    const level_end = std.mem.find(u8, optimized_bin, "aggressive").? + "aggressive".len;
    try testing.expectEqual(zrmir.schema.OptLevel.aggressive, zrmir.binary.optLevel(arena, optimized_bin[0..level_end]).?);

    // Whatever the reader refuses before the level has none: cut short, a level nobody knows, JSON.
    try testing.expectEqual(null, zrmir.binary.optLevel(arena, optimized_bin[0 .. level_end - 1]));
    try testing.expectEqual(null, zrmir.binary.optLevel(arena, zrmir.binary.magic));
    const renamed = try std.mem.replaceOwned(u8, arena, optimized_bin, "aggressive", "aggressivf");
    try testing.expectEqual(null, zrmir.binary.optLevel(arena, renamed));
    try testing.expectEqual(null, zrmir.binary.optLevel(arena, minimal));
}

test "a malformed binary module is an error with its place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostic: zrmir.Diagnostic = .{};
    const module = try zrmir.check(arena, minimal, &diagnostic);
    const bin = try zrmir.binary.encode(arena, &module);

    try testing.expectError(error.Malformed, zrmir.load(arena, bin[0 .. bin.len - 1], &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.message, "ends in the middle of a value") != null);

    const longer = try std.mem.concat(arena, u8, &.{ bin, "x" });
    try testing.expectError(error.Malformed, zrmir.load(arena, longer, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.message, "1 bytes after the module") != null);

    // `return` renamed to a tag nobody knows: the same length, so nothing else moves.
    const renamed = try std.mem.replaceOwned(u8, arena, bin, "return", "yields");
    try testing.expectError(error.Malformed, zrmir.load(arena, renamed, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.message, "unknown tag `yields`") != null);

    // The version is the byte after the magic string `ZRMIR`.
    const versioned = try arena.dupe(u8, bin);
    versioned[zrmir.binary.magic.len + 1 + zrmir.schema.magic.len] = 1;
    try testing.expectError(error.Malformed, zrmir.load(arena, versioned, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.message, "ZRMIR version 1 is not supported") != null);
}
