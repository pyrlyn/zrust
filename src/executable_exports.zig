//! Whether the driver has an executable linked without exported symbols.
//!
//! On Apple targets the linker exports every global symbol of an executable, and rustc leaves it so. Nothing reads
//! that table unless the program looks its own symbols up at run time or loads plug-ins that link back to it, and it
//! is 45 MB over the executables of the tokio test build (docs/perf/2026-12-executable-exports.md). So the driver
//! asks the linker for none, where the command line shows an executable linked the default way and asks for no
//! exports itself. rustc's `-Zexport-executable-symbols` is how a program says it needs them.
//!
//! Nothing here touches the disk or runs rustc, so the rule can be tested on its own.

const std = @import("std");
const rustc_args = @import("rustc_args.zig");

/// What the driver adds: the linker's option, in the spelling of the C compiler rustc links with on Apple targets
/// unless told otherwise.
pub const link_arg = "-Clink-arg=-Wl,-no_exported_symbols";

/// `args`, with `link_arg` after them if the rule applies. `host_is_apple`: whether rustc compiles for an Apple
/// target when no `--target` says which.
pub fn withRule(arena: std.mem.Allocator, args: []const []const u8, host_is_apple: bool) ![]const []const u8 {
    if (!applies(args, host_is_apple)) return args;
    return std.mem.concat(arena, []const u8, &.{ args, &.{link_arg} });
}

/// Whether `args` link an executable for an Apple target with the target's own linker, and nothing in them is
/// about the executable's exports or could be: an option the driver cannot be sure of leaves the command line as
/// it is.
pub fn applies(args: []const []const u8, host_is_apple: bool) bool {
    var apple = host_is_apple;
    var is_test = false;
    var executable = false;
    var other_crate_type = false;
    var index: usize = 0;
    while (index < args.len) {
        const option = rustc_args.optionAt(args, index) orelse {
            if (rustc_args.isResponseFile(args[index])) return false;
            if (std.mem.eql(u8, args[index], test_flag)) is_test = true;
            index += 1;
            continue;
        };
        index += option.args;
        switch (option.name) {
            .crate_type => {
                var types = std.mem.splitScalar(u8, option.value, ',');
                while (types.next()) |crate_type| {
                    if (std.mem.eql(u8, crate_type, executable_crate_type)) executable = true else other_crate_type = true;
                }
            },
            .target => apple = isAppleTriple(option.value),
            .codegen => if (choosesLinker(option.value) or linksWithExports(option.value)) return false,
            .unstable => if (nameIs(option.value, export_executable_symbols) or linksWithExports(option.value)) return false,
            else => {},
        }
    }
    // A crate type is the same for every output of the compilation, and a library needs its exports. `--test`
    // makes an executable of whatever the crate is.
    return apple and (is_test or (executable and !other_crate_type));
}

const test_flag = "--test";
const executable_crate_type = "bin";
const export_executable_symbols = "export-executable-symbols";

/// What the name of an Apple target has between its architecture and its system.
const apple_vendor = "-apple-";
/// How a target that is a file of its own description ends: its name says nothing certain of the target.
const target_file_suffix = ".json";

fn isAppleTriple(target: []const u8) bool {
    if (std.mem.endsWith(u8, target, target_file_suffix)) return false;
    return std.mem.indexOf(u8, target, apple_vendor) != null;
}

/// The codegen options that say what links: `link_arg` is in the spelling of the default linker only.
const linker_options = [_][]const u8{ "linker", "linker-flavor" };

fn choosesLinker(option: []const u8) bool {
    for (linker_options) |name| {
        if (nameIs(option, name)) return true;
    }
    return false;
}

/// The name of a `-C` or `-Z` option: what comes before its `=`, if it has one.
fn nameOf(option: []const u8) []const u8 {
    return option[0 .. std.mem.indexOfScalar(u8, option, '=') orelse option.len];
}

/// Whether `written` is `name`, which is spelled with hyphens. rustc reads a `_` in the name of a `-C` or `-Z`
/// option as a `-`, so `linker_flavor` is `linker-flavor`.
fn sameSpelling(written: []const u8, name: []const u8) bool {
    if (written.len != name.len) return false;
    for (written, name) |w, n| {
        if (w != n and !(w == '_' and n == '-')) return false;
    }
    return true;
}

fn nameIs(option: []const u8, name: []const u8) bool {
    return sameSpelling(nameOf(option), name);
}

/// Whether the name of `option` has `word` in it, in either spelling.
fn nameHas(option: []const u8, word: []const u8) bool {
    const written = nameOf(option);
    if (written.len < word.len) return false;
    for (0..written.len - word.len + 1) |start| {
        if (sameSpelling(written[start..][0..word.len], word)) return true;
    }
    return false;
}

/// What the options that pass arguments on to the linker have in their names (`link-arg`, `link-args`,
/// `pre-link-args`, …), and what an argument about exported symbols has in it (`-exported_symbols_list`,
/// `-export_dynamic`, …). The linker refuses some of those together with `link_arg`.
const link_arg_word = "link-arg";
const export_word = "export";

fn linksWithExports(option: []const u8) bool {
    return nameHas(option, link_arg_word) and std.mem.indexOf(u8, option, export_word) != null;
}

const testing = std.testing;

/// What Cargo passes for a test target and for a binary, as far as the rule reads it.
const cargo_test = [_][]const u8{ "--crate-name", "sync_mutex", "--edition=2021", "tokio/tests/sync_mutex.rs", "--emit=dep-info,link", "-C", "debuginfo=2", "--test", "-C", "metadata=0123abcd" };
const cargo_bin = [_][]const u8{ "--crate-name", "hello", "src/main.rs", "--crate-type", "bin", "--emit=dep-info,link", "-C", "debuginfo=2" };

fn expectRule(expected: bool, base: []const []const u8, more: []const []const u8, host_is_apple: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const args = try std.mem.concat(arena.allocator(), []const u8, &.{ base, more });
    try testing.expectEqual(expected, applies(args, host_is_apple));
}

test "a test and a binary for an Apple host are linked without exports" {
    try expectRule(true, &cargo_test, &.{}, true);
    try expectRule(true, &cargo_bin, &.{}, true);
    try expectRule(true, &.{ "main.rs", "--crate-type=bin" }, &.{}, true);
}

test "the rule adds the linker's option after the arguments, and nothing where it does not apply" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const linked = try withRule(arena.allocator(), &cargo_bin, true);
    try testing.expectEqual(cargo_bin.len + 1, linked.len);
    try testing.expectEqualStrings(link_arg, linked[cargo_bin.len]);
    try testing.expectEqualStrings(cargo_bin[0], linked[0]);
    const untouched = try withRule(arena.allocator(), &cargo_bin, false);
    try testing.expectEqual(cargo_bin.len, untouched.len);
}

test "a library keeps its exports, alone or next to a binary" {
    try expectRule(false, &.{ "lib.rs", "--crate-type", "dylib" }, &.{}, true);
    try expectRule(false, &.{ "lib.rs", "--crate-type", "proc-macro" }, &.{}, true);
    try expectRule(false, &.{ "lib.rs", "--crate-type", "bin,cdylib" }, &.{}, true);
    try expectRule(false, &.{ "lib.rs", "--crate-type", "bin", "--crate-type=staticlib" }, &.{}, true);
}

test "a crate whose type only the source says is left alone" {
    try expectRule(false, &.{"main.rs"}, &.{}, true);
}

test "the target decides, and the host only where no target is named" {
    try expectRule(false, &cargo_bin, &.{}, false);
    try expectRule(true, &cargo_bin, &.{ "--target", "aarch64-apple-darwin" }, false);
    try expectRule(true, &cargo_bin, &.{"--target=aarch64-apple-ios"}, false);
    try expectRule(false, &cargo_bin, &.{ "--target", "x86_64-unknown-linux-gnu" }, true);
    try expectRule(false, &cargo_bin, &.{ "--target", "specs/aarch64-apple-custom.json" }, true);
}

test "a command line that chooses its linker is left alone" {
    try expectRule(false, &cargo_bin, &.{ "-C", "linker=ld64.lld" }, true);
    try expectRule(false, &cargo_bin, &.{"-Clinker-flavor=ld"}, true);
    try expectRule(true, &cargo_bin, &.{ "-C", "linker-plugin-lto" }, true);
}

test "a command line that asks for exports keeps them" {
    try expectRule(false, &cargo_bin, &.{"-Zexport-executable-symbols"}, true);
    try expectRule(false, &cargo_test, &.{ "-Z", "export-executable-symbols=yes" }, true);
    try expectRule(false, &cargo_bin, &.{ "-C", "link-arg=-Wl,-exported_symbols_list,list.txt" }, true);
    try expectRule(false, &cargo_bin, &.{"-Clink-args=-Wl,-export_dynamic"}, true);
    try expectRule(false, &cargo_bin, &.{"-Zpre-link-args=-Wl,-exported_symbol,_main"}, true);
    try expectRule(true, &cargo_bin, &.{ "-C", "link-arg=-Wl,-dead_strip" }, true);
}

test "an option name spelled with underscores is the same option" {
    try expectRule(false, &cargo_bin, &.{"-Zexport_executable_symbols"}, true);
    try expectRule(false, &cargo_bin, &.{ "-C", "link_arg=-Wl,-exported_symbols_list,list.txt" }, true);
    try expectRule(false, &cargo_bin, &.{"-Zpre_link_args=-Wl,-exported_symbol,_main"}, true);
    try expectRule(false, &cargo_bin, &.{"-Clinker_flavor=ld"}, true);
    try expectRule(true, &cargo_bin, &.{ "-C", "link_arg=-Wl,-dead_strip" }, true);
}

test "a command line that is partly in a file is left alone" {
    try expectRule(false, &cargo_bin, &.{"@args.txt"}, true);
}
