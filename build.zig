const std = @import("std");

const version = @import("build.zig.zon").version;
const incremental_choice = @import("src/incremental.zig");

/// The LLVM major version Zig 0.17.1 is built against. `zrust-codegen` must not drift from it.
const llvm_major = "22";

/// The library with the LLVM half of `zrust-codegen`, without the prefix and suffix the target gives a library.
const codegen_llvm_name = "zrust_codegen_llvm";

pub fn build(b: *std.Build) void {
    // A leftover profiling session's ZRUST_BACKEND=zjit-debug turns LLVM fallbacks into
    // errors, ZRUST_INCREMENTAL=always flips the incremental tests, and ZRUST_RUSTC
    // changes crate-cache keys. Same idea as addRustCommand dropping RUSTUP_TOOLCHAIN.
    for ([_][]const u8{
        "ZRUST_BACKEND",
        "ZRUST_INCREMENTAL",
        "ZRUST_CODEGEN_TIMES",
        "ZRUST_RUSTC",
        "ZRUST_ZJIT_VERBOSE",
        "ZRUST_BACKEND_AUDIT",
        "CARGO_TARGET_DIR",
    }) |name| {
        _ = b.graph.environ_map.swapRemove(name);
    }

    const target = b.standardTargetOptions(.{});
    // Optimized unless asked otherwise: a debug build of the code generator takes several times longer over a crate,
    // most of it decoding ZRMIR. The safety checks stay on, so a fault in the lowering is a panic that names its line.
    const optimize = b.option(
        std.builtin.Optimize,
        "optimize",
        "Prioritize performance, safety, or binary size (default: safe)",
    ) orelse .safe;
    const llvm_config = b.option(
        []const u8,
        "llvm-config",
        "llvm-config of an LLVM " ++ llvm_major ++ " install (default: llvm-config from PATH)",
    ) orelse "llvm-config";

    const options = b.addOptions();
    const release_version = b.option([]const u8, "release-version", "Version embedded in a distribution build");
    options.addOption([]const u8, "version", release_version orelse version);
    const rust_toolchain = rustToolchain(b);
    options.addOption([]const u8, "rust_toolchain", rust_toolchain);
    options.addOption([]const u8, "rustc_path", if (release_version != null) "" else pinnedRustc(b, rust_toolchain));

    const zrust = b.addExecutable(.{
        .name = "zrust",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    zrust.root_module.addOptions("build_options", options);
    b.installArtifact(zrust);
    // The same program under the name that makes it `zrust rustc`, for Cargo's RUSTC.
    b.getInstallStep().dependOn(&b.addInstallArtifact(zrust, .{
        .dest_sub_path = b.fmt("zrust-rustc{s}", .{target.result.exeFileExt()}),
    }).step);

    const llvm = findLlvm(b, llvm_config);
    const llvm_bin_dir = trim(b.run(&.{ llvm_config, "--bindir" }));
    const llvm_c = b.addTranslateC(.{
        .root_source_file = b.path("src/llvm/c.h"),
        .target = target,
        .optimize = optimize,
    });
    llvm_c.addSystemIncludePath(.{ .cwd_relative = llvm.include_dir });

    // Everything of the code generator that needs LLVM is a library of its own, which `zrust-codegen` loads the first
    // time a build needs LLVM (`src/codegen/llvm_library.zig`): loading libLLVM is most of what a launch costs, and
    // most launches of a build compile nothing with it.
    const codegen_llvm = b.addLibrary(.{
        .name = codegen_llvm_name,
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codegen_llvm.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    codegen_llvm.root_module.addOptions("build_options", options);
    codegen_llvm.root_module.addImport("llvm_c", llvm_c.createModule());
    codegen_llvm.root_module.addLibraryPath(.{ .cwd_relative = llvm.lib_dir });
    // libLLVM lives outside the system search path (mise or a versioned prefix), so the library carries its location.
    codegen_llvm.root_module.addRPath(.{ .cwd_relative = llvm.lib_dir });
    codegen_llvm.root_module.linkSystemLibrary("LLVM-" ++ llvm_major, .{ .use_pkg_config = .no });
    // In `lib`, next to the shim, where `zrust-codegen` looks for it from `bin`.
    b.installArtifact(codegen_llvm);
    options.addOption([]const u8, "codegen_llvm_library", b.fmt("{s}{s}{s}", .{
        target.result.libPrefix(), codegen_llvm_name, target.result.dynamicLibSuffix(),
    }));

    const codegen = b.addExecutable(.{
        .name = "zrust-codegen",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/codegen_main.zig"),
            .target = target,
            .optimize = optimize,
            // The C library's loader is what loads the LLVM half and the libLLVM it needs.
            .link_libc = true,
        }),
    });
    codegen.root_module.addOptions("build_options", options);
    // zjit compiles unoptimized builds without LLVM (docs/ZJIT.md). Only its x86-64 and AArch64 code generators are
    // needed, and none of its bytecode front end. `-Dzjit-fast` is for measuring what zjit's own checks cost
    // (docs/ZJIT.md): without them a fault in zjit is wrong machine code instead of a failed build.
    const zjit_fast = b.option(bool, "zjit-fast", "Build zjit without its runtime checks, to measure them (default: off)") orelse false;
    const zjit = b.dependency("zjit", .{
        .target = target,
        .optimize = if (zjit_fast) .fast else optimize,
        .bc2jit = false,
        .targets = "x86_64,aarch64",
    });
    codegen.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    b.installArtifact(codegen);

    // The runner of the opt-in JIT mode, and under its other name the linker that writes launchers for it (docs/ZJIT.md).
    const jit = b.addExecutable(.{
        .name = "zrust-jit",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/jit_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    // It links what it runs itself, on zjit's executable memory: no LLVM.
    jit.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    // The GDB JIT interface's symbols, without debug info: a debug map stab of them misleads LLDB (src/jit/gdb_jit.zig).
    const gdb_jit = b.addObject(.{
        .name = "gdb_jit",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/jit/gdb_jit.zig"), .target = target, .optimize = optimize, .strip = true }),
    });
    jit.root_module.addObject(gdb_jit);
    const install_jit = b.addInstallArtifact(jit, .{});
    const install_jit_ld = b.addInstallArtifact(jit, .{
        .dest_sub_path = b.fmt("zrust-jit-ld{s}", .{target.result.exeFileExt()}),
    });
    b.getInstallStep().dependOn(&install_jit.step);
    b.getInstallStep().dependOn(&install_jit_ld.step);
    const jit_step = b.step("jit", "Build only the JIT mode's runner and linker (zrust-jit, zrust-jit-ld)");
    jit_step.dependOn(&install_jit.step);
    jit_step.dependOn(&install_jit_ld.step);

    const shim = installShim(b);
    // A separate host tool keeps the experiment out of regular builds and release packages.
    const mir = b.addExecutable(.{
        .name = "zrust-run-mir",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mir_main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    mir.root_module.addOptions("build_options", options);
    mir.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    mir.root_module.addAnonymousImport("mir_adapter.rs", .{ .root_source_file = b.path("shim/src/mir_adapter.rs") });
    const mir_step = b.step("mir-runner", "Build the experimental MIR runner and its shim");
    mir_step.dependOn(&b.addInstallArtifact(mir, .{}).step);
    mir_step.dependOn(shim.install);

    const test_step = b.step("test", "Run the tests");
    const run_pass_step = b.step("test-run-pass", "Build and run the programs in tests/run-pass");
    test_step.dependOn(run_pass_step);

    const driver_tests = b.addRunArtifact(b.addTest(.{ .root_module = zrust.root_module }));
    test_step.dependOn(&driver_tests.step);

    const mir_tests = b.addRunArtifact(b.addTest(.{ .root_module = mir.root_module }));
    test_step.dependOn(&mir_tests.step);
    b.step("test-mir-unit", "Run the MIR runner's unit tests").dependOn(&mir_tests.step);
    b.step("test-driver", "Run driver argument tests").dependOn(&driver_tests.step);

    const zrmir_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zrmir.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(zrmir_tests).step);

    // The frontend cache's hashing and dependency graph (docs/FRONTEND_CACHE.md, step 1).
    const frontend_cache_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frontend_cache.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(frontend_cache_tests).step);

    const cargo_set_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cargo_set.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(cargo_set_tests).step);

    // The runner's linker: objects, archives, relocations, thread-locals, unwind info (src/jit/).
    const jit_link_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/jit/link.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    jit_link_tests.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    jit_link_tests.root_module.addObject(gdb_jit);
    const run_jit_link_tests = b.addRunArtifact(jit_link_tests);
    test_step.dependOn(&run_jit_link_tests.step);
    b.step("test-jit-link", "Run the unit tests of the JIT mode's linker").dependOn(&run_jit_link_tests.step);

    // The linker that writes launchers: its arguments, its files and the names it gives.
    const run_jit_tests = b.addRunArtifact(b.addTest(.{ .root_module = jit.root_module }));
    test_step.dependOn(&run_jit_tests.step);
    b.step("test-jit", "Run the unit tests of the JIT mode's runner").dependOn(&run_jit_tests.step);

    // The driver's choice of the crates rustc compiles incrementally.
    const incremental_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/incremental.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(incremental_tests).step);

    // The driver's rule for the exported symbols of an executable.
    const executable_exports_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/executable_exports.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(executable_exports_tests).step);

    // The native atomic writer can be compiled and tested independently of the compiler or LLVM provider.
    const atomic_object_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/atomics_native_object_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    atomic_object_tests.root_module.addImport("pyrlyn_jit", zjit.module("pyrlyn_jit"));
    const atomic_object_run = b.addRunArtifact(atomic_object_tests);
    b.step("test-native-atomic-object", "Test the native atomic helper object writer").dependOn(&atomic_object_run.step);
    test_step.dependOn(&atomic_object_run.step);

    // Fixed-array subslice resolution is shared and independently testable without LLVM.
    const array_subslice_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/array_subslice_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(array_subslice_tests).step);

    // The code generator's own unit tests, and those of its LLVM half, linked against LLVM like the library.
    const codegen_tests = b.addTest(.{ .root_module = codegen.root_module });
    test_step.dependOn(&b.addRunArtifact(codegen_tests).step);
    const codegen_llvm_tests = b.addTest(.{ .root_module = codegen_llvm.root_module });
    test_step.dependOn(&b.addRunArtifact(codegen_llvm_tests).step);

    for (runPassPrograms(b)) |*program| {
        test_step.dependOn(addDumpTest(b, program.source, program.rustc_flags));
        test_step.dependOn(addDumpTest(b, program.source, concat(b, program.rustc_flags, &.{"-O"})));
        addRunPassTests(b, run_pass_step, program);
        if (program.zjit_strict) test_step.dependOn(addZjitObjectTest(b, program, llvm_bin_dir));
        if (std.mem.eql(u8, program.name, linkage_names_program)) addLinkageNameTests(b, test_step, program, llvm_bin_dir);
    }
    addZjitRefusalTests(b, test_step, target.result.cpu.arch);
    addLtoRefusalTests(b, test_step);
    addOptionRefusalTests(b, test_step);
    test_step.dependOn(addExternWeakTest(b));
    test_step.dependOn(addEmulatedTlsTest(b));
    addMultiCrateTests(b, test_step);

    // The shim's own unit tests, such as those of the placeholders for type names (`shim/src/deferred_names.rs`).
    const shim_tests = addRustCommand(b, &.{ "cargo", "test", "--release", "--locked" });
    shim_tests.setName("run the shim's unit tests");
    shim_tests.setCwd(b.path("shim"));
    // After the shim itself: both lock cargo's target directory.
    shim_tests.step.dependOn(shim.build);
    shim_tests.expectStdOutMatch("test result: ok");
    shim_tests.expectExitCode(0);
    // Cargo's progress, which would otherwise be shown as if something went wrong.
    _ = shim_tests.captureStdErr(.{});
    test_step.dependOn(&shim_tests.step);

    // The largest Rust program in the repository whose license is ours to test with: about two thousand lines that
    // lean on generics, closures, trait objects and `std` collections far harder than `tests/run-pass` does.
    const shim_crate = b.path("shim/src/lib.rs");
    const crate_args: []const []const u8 = &.{ "--edition", "2024", "--crate-type", "rlib" };
    test_step.dependOn(addDumpTest(b, shim_crate, crate_args));
    test_step.dependOn(addDumpTest(b, shim_crate, crate_args ++ .{"-O"}));

    test_step.dependOn(addDriverlessTest(b, shim));
    test_step.dependOn(addFailingCodegenTest(b, shim, true));
    test_step.dependOn(addFailingCodegenTest(b, shim, false));
    test_step.dependOn(addCodegenThreadsTest(b, shim, .{ .name = "pass the jobserver's thread count to the code generator", .expect = "--threads " }));
    test_step.dependOn(addCodegenThreadsTest(b, shim, .{
        .name = "pass one thread to the code generator for -j1",
        .rustc_args = &.{ "-Zunstable-options", "-j1" },
        .expect = "--threads 1 --stdin --in ",
    }));
    // The pinned nightly's frontend is parallel unless told otherwise, so each test names the frontend it means:
    // a sequential one sends units in order, a parallel one sends them as they are encoded, each with its index.
    test_step.dependOn(addCodegenThreadsTest(b, shim, .{
        .name = "pass ZRUST_CODEGEN_THREADS to the code generator",
        .rustc_args = &.{ "-Zunstable-options", "--jobs-frontend", "1" },
        .threads = "3",
        .expect = "--threads 3 --stdin --in ",
    }));
    test_step.dependOn(addCodegenThreadsTest(b, shim, .{
        .name = "stream indexed units to the code generator from a parallel frontend",
        .rustc_args = &.{ "-Zunstable-options", "--jobs-frontend", "2" },
        .threads = "3",
        .expect = "--threads 3 --stdin-indexed --in ",
    }));
    test_step.dependOn(addCodegenThreadsTest(b, shim, .{
        .name = "refuse a ZRUST_CODEGEN_THREADS that is not a count",
        .threads = "0",
        .expect = "error: zrust: ZRUST_CODEGEN_THREADS is `0`; set it to a count of at least 1",
    }));
    test_step.dependOn(addNamelessStreamTest(b, shim));
    test_step.dependOn(addThreadCountTest(b, codegen));
    test_step.dependOn(addEveryFailureTest(b, codegen));
    test_step.dependOn(addIndexedStreamTest(b, codegen, "refuse an indexed module past the last --in", "\x05\x00\x00\x00", "zrust-codegen: invalid or duplicate module index 5 (of 2)"));
    test_step.dependOn(addIndexedStreamTest(b, codegen, "refuse an indexed module sent twice", "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x00", "zrust-codegen: invalid or duplicate module index 0 (of 2)"));
    test_step.dependOn(addIndexedStreamTest(b, codegen, "refuse an indexed stream cut inside an index", "\x01\x00", "zrust-codegen: the standard input ends before module 1 of 2"));
    test_step.dependOn(addCutStreamTest(b, codegen));
    test_step.dependOn(addUnpairedOutputTest(b, codegen));
    test_step.dependOn(addVerifyValueTest(b, codegen));
    test_step.dependOn(addUnverifiedBuildTest(b));
    test_step.dependOn(addIncrementalReuseTest(b));
    test_step.dependOn(addIncrementalEditTest(b));
    test_step.dependOn(addIncrementalChoiceTest(b));
    // Only an Apple linker exports an executable's symbols unasked (src/executable_exports.zig).
    if (target.result.os.tag.isDarwin()) test_step.dependOn(addExecutableExportsTest(b));
    // Only there do the objects of a linked crate stay beside it, for their debug information.
    if (target.result.os.tag.isDarwin()) test_step.dependOn(addStaleObjectsTest(b));
    test_step.dependOn(addObjectCacheTest(b));
    test_step.dependOn(addCacheReportFileTest(b));
    test_step.dependOn(addOptimizedObjectCacheTest(b));
    test_step.dependOn(addCrateCacheWorktreeTest(b));
    addLlvmOnDemandTests(b, test_step, codegen, target);
    test_step.dependOn(addZjitObjectCacheTest(b));
    // JIT mode is Apple Silicon only so far (docs/ZJIT.md).
    if (target.result.os.tag.isDarwin() and target.result.cpu.arch == .aarch64) {
        test_step.dependOn(addJitDylibFailureTest(b, false));
        test_step.dependOn(addJitDylibFailureTest(b, true));
        test_step.dependOn(addJitModeTest(b, "jit_mode.rs", &.{"-Ztls-model=emulated"},
            \\args ["one", "two"]
            \\tls 42 1
            \\std tls 1
            \\cleanup caught true
            \\drop caught true
            \\run again with ["x"]
            \\
        ));
        const cargo_jit = b.addSystemCommand(&.{"sh"});
        cargo_jit.addFileArg(b.path("tests/support/cargo-jit.sh"));
        cargo_jit.addFileArg(b.graph.path(.install_bin, "zrust"));
        cargo_jit.addFileArg(b.path("tests/zjit-refusals/variadic_call.rs"));
        cargo_jit.step.dependOn(b.getInstallStep());
        cargo_jit.has_side_effects = true;
        cargo_jit.expectStdOutMatch("native Cargo profiles ok");
        cargo_jit.expectExitCode(0);
        b.step("test-cargo-jit", "Check strict Cargo dev launches and optimized release isolation").dependOn(&cargo_jit.step);
        test_step.dependOn(&cargo_jit.step);
        // A library and a program that uses it: every kind of edit, taken back at the end, strict and optimized.
        const edit_kinds = b.step("test-edit-kinds", "Check incremental Cargo rebuilds across two crates after every kind of edit");
        for ([_][]const u8{ "dev", "release" }) |profile| {
            const run = b.addSystemCommand(&.{"sh"});
            run.addFileArg(b.path("tests/support/edit-kinds.sh"));
            run.addFileArg(b.graph.path(.install_bin, "zrust"));
            run.addArg(profile);
            run.step.dependOn(b.getInstallStep());
            run.has_side_effects = true;
            run.expectStdOutEqual(b.fmt("edit kinds ok ({s})\n", .{profile}));
            run.expectExitCode(0);
            edit_kinds.dependOn(&run.step);
        }
        test_step.dependOn(edit_kinds);
        const line_coverage = b.addSystemCommand(&.{"python3"});
        line_coverage.addFileArg(b.path("tests/support/line-coverage.py"));
        line_coverage.addFileArg(b.graph.path(.install_bin, "zrust-rustc"));
        line_coverage.addArg(pinnedRustc(b, rust_toolchain));
        line_coverage.step.dependOn(b.getInstallStep());
        line_coverage.has_side_effects = true;
        line_coverage.expectStdOutMatch("line coverage ok");
        line_coverage.expectExitCode(0);
        b.step("test-line-coverage", "Check that two crates have the line tables stock rustc gives them").dependOn(&line_coverage.step);
        test_step.dependOn(&line_coverage.step);
        const cargo_sets = b.addSystemCommand(&.{"sh"});
        cargo_sets.addFileArg(b.path("tests/support/cargo-sets.sh"));
        cargo_sets.addFileArg(b.graph.path(.install_bin, "zrust"));
        cargo_sets.step.dependOn(b.getInstallStep());
        cargo_sets.has_side_effects = true;
        cargo_sets.expectStdOutMatch("prepared Cargo sets ok");
        cargo_sets.expectExitCode(0);
        b.step("test-cargo-sets", "Check prepared Cargo sets: hits, misses, damage and stale inputs").dependOn(&cargo_sets.step);
        test_step.dependOn(&cargo_sets.step);
        const generics_list = b.addSystemCommand(&.{"sh"});
        generics_list.addFileArg(b.path("tests/support/generics-list.sh"));
        generics_list.addFileArg(b.graph.path(.install_bin, "zrust"));
        generics_list.step.dependOn(b.getInstallStep());
        generics_list.has_side_effects = true;
        generics_list.expectStdOutMatch("lists of generic functions ok");
        generics_list.expectExitCode(0);
        b.step("test-generics-list", "Check that libraries share generic functions through the list beside their metadata").dependOn(&generics_list.step);
        test_step.dependOn(&generics_list.step);
        const deferred_mir = b.addSystemCommand(&.{"sh"});
        deferred_mir.addFileArg(b.path("tests/support/deferred-mir-check.sh"));
        deferred_mir.addFileArg(b.graph.path(.install_bin, "zrust-rustc"));
        deferred_mir.step.dependOn(b.getInstallStep());
        deferred_mir.has_side_effects = true;
        deferred_mir.expectStdOutMatch("metadata precedes MIR_checking, borrowck still fails, eager order restored, #[expect] kept");
        deferred_mir.expectExitCode(0);
        b.step("test-deferred-mir-check", "Check that a debug library's metadata leaves before MIR_checking and that borrowck still fails").dependOn(&deferred_mir.step);
        test_step.dependOn(&deferred_mir.step);
        const parallel_frontend = b.addSystemCommand(&.{"sh"});
        parallel_frontend.addFileArg(b.path("tests/support/parallel-frontend.sh"));
        parallel_frontend.addFileArg(b.graph.path(.install_bin, "zrust-rustc"));
        parallel_frontend.step.dependOn(b.getInstallStep());
        parallel_frontend.has_side_effects = true;
        parallel_frontend.expectStdOutMatch("the errors are the same with eight frontend threads");
        parallel_frontend.expectExitCode(0);
        b.step("test-parallel-frontend", "Check that frontend threads change no object, reuse or error").dependOn(&parallel_frontend.step);
        test_step.dependOn(&parallel_frontend.step);
        // Native thread-locals: initial values in every thread, destructors at thread exit.
        test_step.dependOn(addJitModeTest(b, "jit_tls.rs", &.{},
            \\drop 1
            \\thread 1: 12
            \\drop 2
            \\thread 2: 13
            \\drop 3
            \\thread 3: 14
            \\main: 21
            \\
        ));
        // With debug info: a panic across an rlib's codegen units, and LLDB at a source line of JIT-ed code.
        const debug_unwind = b.addSystemCommand(&.{"sh"});
        debug_unwind.addFileArg(b.path("tests/support/jit-debug-unwind.sh"));
        debug_unwind.addFileArg(b.graph.path(.install_bin, "zrust"));
        debug_unwind.addFileArg(b.path("tests/jit/unwind_dep.rs"));
        debug_unwind.addFileArg(b.path("tests/jit/unwind_main.rs"));
        debug_unwind.step.dependOn(b.getInstallStep());
        debug_unwind.has_side_effects = true;
        debug_unwind.expectStdOutEqual("jit debug and unwind ok\n");
        debug_unwind.expectExitCode(0);
        b.step("test-jit-debug-unwind", "Check JIT mode with debug info: unwinding across codegen units, LLDB breakpoints").dependOn(&debug_unwind.step);
        test_step.dependOn(&debug_unwind.step);
        // Starts from the stored image, patched after every kind of edit, against a full link of the same inputs.
        const jit_image = b.step("test-jit-image", "Check JIT starts from a stored image: every kind of edit, damage, starts at once");
        for ([_][]const u8{ "edits", "random", "faults", "cargo" }) |part| {
            const run = b.addSystemCommand(&.{"python3"});
            run.addFileArg(b.path("tests/support/jit-image.py"));
            run.addFileArg(b.graph.path(.install_bin, "zrust"));
            run.addArg(part);
            run.step.dependOn(b.getInstallStep());
            run.has_side_effects = true;
            run.expectStdOutEqual(b.fmt("jit image {s} ok\n", .{part}));
            run.expectExitCode(0);
            jit_image.dependOn(&run.step);
        }
        test_step.dependOn(jit_image);
    }
    test_step.dependOn(addIncrementalHelpersTest(b));

    const helpers = b.addSystemCommand(&.{"sh"});
    helpers.addFileArg(b.path("tests/support/atomic-helpers.sh"));
    helpers.addFileArg(b.graph.path(.install_bin, "zrust"));
    helpers.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
    helpers.addFileArg(b.path("tests/run-pass/atomics.rs"));
    helpers.step.dependOn(b.getInstallStep());
    helpers.has_side_effects = true;
    helpers.expectStdErrMatch(dump_warning);
    helpers.expectExitCode(0);
    test_step.dependOn(&helpers.step);
    b.step("test-helpers", "Check standalone atomic helper output").dependOn(&helpers.step);
    if (target.result.cpu.arch == .aarch64 or target.result.cpu.arch == .x86_64) {
        const barrier = b.addSystemCommand(&.{"sh"});
        barrier.addFileArg(b.path("tests/support/bare-asm-barrier.sh"));
        barrier.addFileArg(b.graph.path(.install_bin, "zrust"));
        barrier.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        barrier.addFileArg(b.path("tests/support/bare-asm-barrier.rs"));
        barrier.step.dependOn(b.getInstallStep());
        barrier.has_side_effects = true;
        barrier.expectStdOutMatch("bare asm barrier ok");
        barrier.expectExitCode(0);
        b.step("test-bare-asm-barrier", "Preserve inline assembly barriers in LLVM and as a compiler fence in zjit").dependOn(&barrier.step);
        test_step.dependOn(&barrier.step);
    }
    if (target.result.os.tag.isDarwin() and target.result.cpu.arch == .aarch64) {
        const retention = b.addSystemCommand(&.{"sh"});
        retention.addFileArg(b.path("tests/support/macho-linker-retention.sh"));
        retention.addFileArg(b.graph.path(.install_bin, "zrust"));
        retention.addFileArg(b.path("tests/support/macho_linker_keep.rs"));
        retention.addFileArg(b.path("tests/support/macho_keep_macro.rs"));
        retention.addFileArg(b.path("tests/support/macho_keep_consumer.rs"));
        retention.addArg(llvm_bin_dir);
        retention.step.dependOn(b.getInstallStep());
        retention.has_side_effects = true;
        retention.expectStdOutMatch("native Mach-O linker retention ok");
        retention.expectExitCode(0);
        b.step("test-macho-linker-retention", "Check native Mach-O used/linker retention and real proc macro").dependOn(&retention.step);
        test_step.dependOn(&retention.step);

        const va_fixed = b.addSystemCommand(&.{"sh"});
        va_fixed.addFileArg(b.path("tests/support/darwin-fixed-variadic.sh"));
        va_fixed.addFileArg(b.graph.path(.install_bin, "zrust"));
        va_fixed.addFileArg(b.path("tests/support/darwin_fixed_variadic.c"));
        va_fixed.addFileArg(b.path("tests/support/darwin_fixed_variadic.rs"));
        va_fixed.addArg(llvm_bin_dir);
        va_fixed.step.dependOn(b.getInstallStep());
        va_fixed.has_side_effects = true;
        va_fixed.expectStdOutMatch("darwin fixed variadic ABI ok");
        va_fixed.expectExitCode(0);
        b.step("test-darwin-fixed-variadic", "Check fixed-only direct C variadic call ABI and refusal controls").dependOn(&va_fixed.step);
        test_step.dependOn(&va_fixed.step);

        const packed_named = b.addSystemCommand(&.{"sh"});
        packed_named.addFileArg(b.path("tests/support/darwin-packed-named.sh"));
        packed_named.addFileArg(b.graph.path(.install_bin, "zrust"));
        packed_named.addFileArg(b.path("tests/support/darwin_packed_named.c"));
        packed_named.addFileArg(b.path("tests/support/darwin_packed_named.rs"));
        packed_named.addArg(llvm_bin_dir);
        packed_named.step.dependOn(b.getInstallStep());
        packed_named.has_side_effects = true;
        packed_named.expectStdOutMatch("darwin packed named ABI ok");
        packed_named.expectExitCode(0);
        b.step("test-darwin-packed-named", "Check direct packed named scalar ABI and refusal controls").dependOn(&packed_named.step);
        test_step.dependOn(&packed_named.step);

        const vector_abi = b.addSystemCommand(&.{"sh"});
        vector_abi.addFileArg(b.path("tests/support/darwin-vector-abi.sh"));
        vector_abi.addFileArg(b.graph.path(.install_bin, "zrust"));
        vector_abi.addFileArg(b.path("tests/support/darwin_vector_abi.c"));
        vector_abi.addFileArg(b.path("tests/support/darwin_vector_abi.rs"));
        vector_abi.addArg(llvm_bin_dir);
        vector_abi.step.dependOn(b.getInstallStep());
        vector_abi.has_side_effects = true;
        vector_abi.expectStdOutMatch("darwin vector ABI ok");
        vector_abi.expectExitCode(0);
        b.step("test-darwin-vector-abi", "Check exact 128-bit native vector C ABI and refusal controls").dependOn(&vector_abi.step);
        test_step.dependOn(&vector_abi.step);

        const vector_ops = b.addSystemCommand(&.{"sh"});
        vector_ops.addFileArg(b.path("tests/support/darwin-vector-ops.sh"));
        vector_ops.addFileArg(b.graph.path(.install_bin, "zrust"));
        vector_ops.addFileArg(b.path("tests/support/darwin_vector_ops.rs"));
        vector_ops.addFileArg(b.path("tests/zjit-refusals/simd_funnel.rs"));
        vector_ops.step.dependOn(b.getInstallStep());
        vector_ops.has_side_effects = true;
        vector_ops.expectStdOutMatch("darwin vector ops ok");
        vector_ops.expectExitCode(0);
        b.step("test-darwin-vector-ops", "Check the integer SIMD register forms, the lane-by-lane fallbacks and a refusal control").dependOn(&vector_ops.step);
        test_step.dependOn(&vector_ops.step);

        const rmw = b.addSystemCommand(&.{"sh"});
        rmw.addFileArg(b.path("tests/support/native-atomic-rmw.sh"));
        rmw.addFileArg(b.graph.path(.install_bin, "zrust"));
        rmw.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        rmw.addFileArg(b.path("tests/run-pass/atomic_rmw_leaf.rs"));
        rmw.addFileArg(b.path("tests/support/native_atomic_rmw_contention.rs"));
        rmw.step.dependOn(b.getInstallStep());
        rmw.has_side_effects = true;
        rmw.expectStdErrMatch(dump_warning);
        rmw.expectStdOutMatch("native atomic rmw contention ok");
        rmw.expectExitCode(0);
        b.step("test-native-atomic-rmw", "Run native RMW helper contention fixture").dependOn(&rmw.step);
        test_step.dependOn(&rmw.step);

        const cas = b.addSystemCommand(&.{"sh"});
        cas.addFileArg(b.path("tests/support/native-atomic-rmw.sh"));
        cas.addFileArg(b.graph.path(.install_bin, "zrust"));
        cas.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        cas.addFileArg(b.path("tests/run-pass/atomic_cas_leaf.rs"));
        cas.addFileArg(b.path("tests/support/native_atomic_cas_contention.rs"));
        cas.addArg("atomic_cxchg");
        cas.step.dependOn(b.getInstallStep());
        cas.has_side_effects = true;
        cas.expectStdErrMatch(dump_warning);
        cas.expectStdOutMatch("native atomic cas contention ok");
        cas.expectExitCode(0);
        b.step("test-native-atomic-cas", "Run native CAS helper contention fixture").dependOn(&cas.step);
        test_step.dependOn(&cas.step);

        const bitwise = b.addSystemCommand(&.{"sh"});
        bitwise.addFileArg(b.path("tests/support/native-atomic-rmw.sh"));
        bitwise.addFileArg(b.graph.path(.install_bin, "zrust"));
        bitwise.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        bitwise.addFileArg(b.path("tests/run-pass/atomic_bitwise_leaf.rs"));
        bitwise.addFileArg(b.path("tests/support/native_atomic_bitwise_contention.rs"));
        bitwise.addArg("atomic_nand");
        bitwise.step.dependOn(b.getInstallStep());
        bitwise.has_side_effects = true;
        bitwise.expectStdErrMatch(dump_warning);
        bitwise.expectStdOutMatch("native atomic bitwise contention ok");
        bitwise.expectExitCode(0);
        b.step("test-native-atomic-bitwise", "Run native exchange and bitwise helper contention fixture").dependOn(&bitwise.step);
        test_step.dependOn(&bitwise.step);

        const minmax = b.addSystemCommand(&.{"sh"});
        minmax.addFileArg(b.path("tests/support/native-atomic-rmw.sh"));
        minmax.addFileArg(b.graph.path(.install_bin, "zrust"));
        minmax.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        minmax.addFileArg(b.path("tests/run-pass/atomic_minmax_leaf.rs"));
        minmax.addFileArg(b.path("tests/support/native_atomic_minmax_contention.rs"));
        minmax.addArg("atomic_umax");
        minmax.step.dependOn(b.getInstallStep());
        minmax.has_side_effects = true;
        minmax.expectStdErrMatch(dump_warning);
        minmax.expectStdOutMatch("native atomic minmax contention ok");
        minmax.expectExitCode(0);
        b.step("test-native-atomic-minmax", "Run native minimum and maximum helper contention fixture").dependOn(&minmax.step);
        test_step.dependOn(&minmax.step);

        const symbols = b.addSystemCommand(&.{"sh"});
        symbols.addFileArg(b.path("tests/support/native-atomic-symbols.sh"));
        symbols.addFileArg(b.graph.path(.install_bin, "zrust"));
        symbols.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        symbols.addFileArg(b.path("tests/run-pass/atomic_bitwise_leaf.rs"));
        symbols.step.dependOn(b.getInstallStep());
        symbols.has_side_effects = true;
        symbols.expectStdErrMatch(dump_warning);
        symbols.expectStdOutMatch("native atomic symbols ok");
        symbols.expectExitCode(0);
        b.step("test-native-atomic-symbols", "Check native helper symbol inspection with reused objects").dependOn(&symbols.step);
        test_step.dependOn(&symbols.step);
    }

    if ((target.result.os.tag.isDarwin() and target.result.cpu.arch == .aarch64) or
        (target.result.os.tag == .linux and target.result.cpu.arch == .x86_64))
    {
        const wide_pair = b.addSystemCommand(&.{"sh"});
        wide_pair.addFileArg(b.path("tests/support/wide-pair-abi.sh"));
        wide_pair.addFileArg(b.graph.path(.install_bin, "zrust"));
        wide_pair.addFileArg(b.path("tests/support/wide_pair_abi_callee.rs"));
        wide_pair.addFileArg(b.path("tests/support/wide_pair_abi_caller.rs"));
        wide_pair.addFileArg(b.path("tests/support/wide_pair_abi_spill.rs"));
        wide_pair.addFileArg(b.path("tests/support/wide_pair_abi_other.rs"));
        wide_pair.step.dependOn(b.getInstallStep());
        wide_pair.has_side_effects = true;
        wide_pair.expectStdOutMatch("wide Rust pair interop ok");
        wide_pair.expectExitCode(0);
        b.step("test-wide-pair-abi", "Check exact wide Rust pair argument interop and refusal controls").dependOn(&wide_pair.step);
        test_step.dependOn(&wide_pair.step);

        const aggregate = b.addSystemCommand(&.{"sh"});
        aggregate.addFileArg(b.path("tests/support/wide-pair-abi.sh"));
        aggregate.addFileArg(b.graph.path(.install_bin, "zrust"));
        aggregate.addFileArg(b.path("tests/support/aggregate_abi_callee.rs"));
        aggregate.addFileArg(b.path("tests/support/aggregate_abi_caller.rs"));
        aggregate.step.dependOn(b.getInstallStep());
        aggregate.has_side_effects = true;
        aggregate.expectStdOutMatch("wide Rust pair interop ok");
        aggregate.expectExitCode(0);
        b.step("test-aggregate-abi", "Check C structs passed in several registers against stock rustc").dependOn(&aggregate.step);
        test_step.dependOn(&aggregate.step);
    }

    // Vectors are passed directly only in the Rust ABI of Apple's AArch64.
    if (target.result.os.tag.isDarwin() and target.result.cpu.arch == .aarch64) {
        const vector_abi = b.addSystemCommand(&.{"sh"});
        vector_abi.addFileArg(b.path("tests/support/wide-pair-abi.sh"));
        vector_abi.addFileArg(b.graph.path(.install_bin, "zrust"));
        vector_abi.addFileArg(b.path("tests/support/vector_abi_callee.rs"));
        vector_abi.addFileArg(b.path("tests/support/vector_abi_caller.rs"));
        vector_abi.step.dependOn(b.getInstallStep());
        vector_abi.has_side_effects = true;
        vector_abi.expectStdOutMatch("wide Rust pair interop ok");
        vector_abi.expectExitCode(0);
        b.step("test-vector-abi", "Check NEON vector arguments beside indirect and pair results against stock rustc").dependOn(&vector_abi.step);
        test_step.dependOn(&vector_abi.step);
    }

    if (target.result.cpu.arch == .aarch64) {
        const isb = b.addSystemCommand(&.{"sh"});
        isb.addFileArg(b.path("tests/support/native-isb.sh"));
        isb.addFileArg(b.graph.path(.install_bin, "zrust"));
        isb.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        isb.addFileArg(b.path("tests/run-pass/aarch64_isb.rs"));
        isb.addFileArg(b.path("tests/zjit-refusals/isb_collision.rs"));
        isb.addArg(llvm_bin_dir);
        isb.addArg(if (target.result.os.tag.isDarwin()) "macho" else "elf");
        isb.step.dependOn(b.getInstallStep());
        isb.has_side_effects = true;
        isb.expectStdErrMatch(dump_warning);
        isb.expectStdOutMatch("native ISB object ok");
        isb.expectExitCode(0);
        b.step("test-native-isb", "Check native AArch64 ISB object, refusal and symbol collision").dependOn(&isb.step);
        test_step.dependOn(&isb.step);
    }

    test_step.dependOn(addRustcNameTest(b));
    test_step.dependOn(addMissingRustcTest(b));
}

/// The channel rust-toolchain.toml pins. The driver asks rustup for exactly this toolchain: the shim is built
/// against its compiler crates and loads into no other rustc.
fn rustToolchain(b: *std.Build) []const u8 {
    const file = "rust-toolchain.toml";
    const key = "channel = \"";
    const path = b.root.joinString(b.allocator, file) catch @panic("OOM");
    const text = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(64 * 1024)) catch |err| {
        std.process.fatal("cannot read {s}: {s}", .{ file, @errorName(err) });
    };
    const start = (std.mem.find(u8, text, key) orelse std.process.fatal("{s} has no channel", .{file})) + key.len;
    const end = std.mem.findScalarPos(u8, text, start, '"') orelse std.process.fatal("{s} has no channel", .{file});
    return text[start..end];
}

/// The rustc of the pinned nightly, found once here rather than by `rustup run` on every compilation, which costs a
/// rustup process each time. Empty when rustup cannot say: the driver then falls back to `rustup run`.
fn pinnedRustc(b: *std.Build, channel: []const u8) []const u8 {
    var code: u8 = undefined;
    const output = b.runAllowFail(&.{ "rustup", "which", "--toolchain", channel, "rustc" }, &code, .ignore) catch return "";
    return trim(output);
}

const Llvm = struct {
    include_dir: []const u8,
    lib_dir: []const u8,
};

fn findLlvm(b: *std.Build, llvm_config: []const u8) Llvm {
    const found = trim(b.run(&.{ llvm_config, "--version" }));
    if (!std.mem.startsWith(u8, found, llvm_major ++ ".")) {
        std.process.fatal(
            "{s} reports LLVM {s}, but LLVM {s} is required; pass -Dllvm-config=<path>",
            .{ llvm_config, found, llvm_major },
        );
    }
    return .{
        .include_dir = trim(b.run(&.{ llvm_config, "--includedir" })),
        .lib_dir = trim(b.run(&.{ llvm_config, "--libdir" })),
    };
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r\n");
}

const Shim = struct {
    /// The dylib inside cargo's target directory.
    path: std.Build.LazyPath,
    /// The cargo invocation that produces `path`.
    build: *std.Build.Step,
    install: *std.Build.Step,
};

/// Builds the rustc backend shim with cargo and copies it to `zig-out/lib`.
fn installShim(b: *std.Build) Shim {
    // rustc loads the shim into its own process, so it is always built for the host, whatever `-Dtarget` says.
    const host = &b.graph.host.result;
    const file_name = b.fmt("{s}zrust_shim{s}", .{ host.libPrefix(), host.dynamicLibSuffix() });

    const cargo = addRustCommand(b, &.{ "cargo", "build", "--release", "--locked" });
    cargo.setCwd(b.path("shim"));

    const path = b.path(b.fmt("shim/target/release/{s}", .{file_name}));
    const install = b.addInstallLibFile(path, file_name);
    install.step.dependOn(&cargo.step);
    b.getInstallStep().dependOn(&install.step);

    return .{ .path = path, .build = &cargo.step, .install = &install.step };
}

/// A program in `tests/run-pass` and what its header says about it. The header is the comment lines the file starts
/// with:
///
///     // expect-stdout: <a line the program prints>     (once per line)
///     // expect-exit: <the exit code, 0 if absent>
///     // expect-panic: <the assertion that fails>       (the program dies instead of exiting)
///     // rustc-flags: <arguments every compilation of the program needs>
///     // unsupported: <why zrust cannot compile the program yet>
///     // zjit: strict                                   (the unoptimized build is zjit's alone, with no fallback)
const Program = struct {
    name: []const u8,
    source: std.Build.LazyPath,
    rustc_flags: []const []const u8 = &.{},
    stdout: []const u8 = "",
    exit_code: u8 = 0,
    panics: bool = false,
    unsupported: bool = false,
    zjit_strict: bool = false,
};

fn runPassPrograms(b: *std.Build) []const Program {
    const io = b.graph.io;
    const dir_path = "tests/run-pass";
    const full_path = b.root.joinString(b.allocator, dir_path) catch @panic("OOM");
    var dir = std.Io.Dir.cwd().openDir(io, full_path, .{ .iterate = true }) catch |err| {
        std.process.fatal("cannot open {s}: {s}", .{ dir_path, @errorName(err) });
    };
    defer dir.close(io);
    // The steps are made from what the directory holds and what the headers say, so a change to either has to make
    // them anew: the configuration is cached otherwise, and a test would run as its header used to describe it.
    b.dependOnDirectoryContents(b.path(dir_path));

    var programs: std.ArrayList(Program) = .empty;
    var entries = dir.iterate();
    while (entries.next(io) catch |err| std.process.fatal("cannot list {s}: {s}", .{ dir_path, @errorName(err) })) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".rs")) continue;
        const path = b.fmt("{s}/{s}", .{ dir_path, entry.name });
        b.dependOnFileContents(b.path(path));
        const text = dir.readFileAlloc(io, entry.name, b.allocator, .limited(1024 * 1024)) catch |err| {
            std.process.fatal("cannot read {s}: {s}", .{ path, @errorName(err) });
        };
        var program: Program = .{ .name = b.dupe(entry.name), .source = b.path(path) };

        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "// ")) break;
            const colon = std.mem.find(u8, line, ": ") orelse break;
            const key = line["// ".len..colon];
            const value = line[colon + ": ".len ..];
            if (std.mem.eql(u8, key, "expect-stdout")) {
                program.stdout = b.fmt("{s}{s}\n", .{ program.stdout, value });
            } else if (std.mem.eql(u8, key, "expect-exit")) {
                program.exit_code = std.fmt.parseInt(u8, value, 10) catch {
                    std.process.fatal("{s}: `{s}` is not an exit code", .{ path, value });
                };
            } else if (std.mem.eql(u8, key, "expect-panic")) {
                program.panics = true;
            } else if (std.mem.eql(u8, key, "rustc-flags")) {
                var flags: std.ArrayList([]const u8) = .empty;
                var words = std.mem.tokenizeScalar(u8, value, ' ');
                while (words.next()) |word| flags.append(b.allocator, word) catch @panic("OOM");
                program.rustc_flags = flags.items;
            } else if (std.mem.eql(u8, key, "unsupported")) {
                program.unsupported = true;
            } else if (std.mem.eql(u8, key, "zjit")) {
                if (!std.mem.eql(u8, value, "strict")) std.process.fatal("{s}: `zjit: {s}` is not `zjit: strict`", .{ path, value });
                program.zjit_strict = true;
            } else {
                // A misspelled directive would otherwise read as a comment and the test would check less than it says.
                std.process.fatal("{s}: unknown directive `{s}`", .{ path, key });
            }
        }
        programs.append(b.allocator, program) catch @panic("OOM");
    }
    return programs.items;
}

fn concat(b: *std.Build, first: []const []const u8, second: []const []const u8) []const []const u8 {
    return std.mem.concat(b.allocator, []const u8, &.{ first, second }) catch @panic("OOM");
}

/// The installed driver, not the one in the cache: it finds the shim and `zrust-codegen` relative to itself.
/// `tests/multi-crate`: a library and the program that uses it, each crate built by its own compilation, as Cargo
/// builds them, by stock rustc and by zrust with the code generators mixed in every way a build may mix them (zjit
/// alone, the default, LLVM's optimized builds with rustc's default units and with one, a zjit library under an
/// LLVM program and the other way round). Every build prints what stock rustc's does.
fn addMultiCrateTests(b: *std.Build, step: *std.Build.Step) void {
    const Build = struct { backend: ?[]const u8, args: []const []const u8 };
    const Pair = struct { name: []const u8, dep: Build, main: Build };
    const zjit: Build = .{ .backend = "zjit", .args = &.{} };
    const llvm: Build = .{ .backend = "llvm", .args = &.{} };
    const optimized: Build = .{ .backend = null, .args = &.{"-O"} };
    const one_unit: Build = .{ .backend = null, .args = &.{ "-O", "-C", "codegen-units=1" } };
    const pairs = [_]Pair{
        .{ .name = "stock rustc", .dep = .{ .backend = null, .args = &.{} }, .main = .{ .backend = null, .args = &.{} } },
        .{ .name = "zjit alone", .dep = zjit, .main = zjit },
        .{ .name = "zrust -O", .dep = optimized, .main = optimized },
        .{ .name = "zrust -O, one codegen unit", .dep = one_unit, .main = one_unit },
        .{ .name = "a zjit library, an LLVM program", .dep = zjit, .main = llvm },
        .{ .name = "an optimized LLVM library, a zjit program", .dep = optimized, .main = zjit },
    };
    for (pairs, 0..) |pair, index| {
        const stock = index == 0;
        const dep_args = concat(b, pair.dep.args, &.{ "--edition", "2024", "--crate-type", "rlib", "--crate-name", "dep" });
        const dep = multiCrateCompile(b, stock, b.fmt("build tests/multi-crate/dep.rs ({s})", .{pair.name}), "tests/multi-crate/dep.rs", dep_args, pair.dep.backend);
        dep.addArg("-o");
        // Side-effecting runs may share an output directory even for different --extern inputs.
        // Give each pair its own library and executable so parallel rustc processes never share temporaries.
        const rlib = dep.addOutputFileArg(b.fmt("libdep-{d}.rlib", .{index}));

        const main = multiCrateCompile(b, stock, b.fmt("build tests/multi-crate/main.rs ({s})", .{pair.name}), "tests/multi-crate/main.rs", concat(b, pair.main.args, &.{ "--edition", "2024" }), pair.main.backend);
        main.addArg("--extern");
        main.addPrefixedFileArg("dep=", rlib);
        main.addArg("-o");
        const exe = main.addOutputFileArg(b.fmt("main-{d}", .{index}));

        const run = std.Build.Step.Run.create(b, b.fmt("run tests/multi-crate ({s})", .{pair.name}));
        run.addFileArg(exe);
        run.expectStdOutEqual("493e0 45 96\nOk(8) true\n");
        run.expectExitCode(0);
        step.dependOn(&run.step);
    }
}

fn multiCrateCompile(b: *std.Build, stock: bool, name: []const u8, source: []const u8, args: []const []const u8, backend: ?[]const u8) *std.Build.Step.Run {
    if (!stock) {
        const zrust = addZrustRustc(b, name, b.path(source), args);
        if (backend) |which| zrust.setEnvironmentVariable("ZRUST_BACKEND", which);
        zrust.expectExitCode(0);
        return zrust;
    }
    const rustc = addRustCommand(b, &.{"rustc"});
    rustc.setName(name);
    rustc.setCwd(b.path("."));
    rustc.addFileArg(b.path(source));
    rustc.addArgs(args);
    rustc.expectExitCode(0);
    return rustc;
}

/// `-C lto=fat` and `-C lto=thin` make rustc link a program without the objects of the crates it uses, std's
/// included, as if LTO had put their code into the crate's own module; ZRust runs no LTO, so that link failed with
/// undefined symbols. Now it is refused before anything is compiled, and a library, which links nothing, still builds.
fn addLtoRefusalTests(b: *std.Build, step: *std.Build.Step) void {
    const program = b.path("tests/run-pass/hello.rs");
    for ([_][]const u8{ "fat", "thin" }) |lto| {
        const refused = addZrustRustc(b, b.fmt("refuse -C lto={s} for a program", .{lto}), program, &.{ "-O", "-C", b.fmt("lto={s}", .{lto}) });
        refused.addArg("-o");
        _ = refused.addOutputFileArg("hello");
        refused.expectStdErrMatch(b.fmt("zrust: `-C lto={s}` is not supported", .{lto}));
        refused.expectExitCode(1);
        step.dependOn(&refused.step);
    }
    // A bare `-C lto` means fat, and a static library or a cdylib links like a program: refused the same way.
    const Refusal = struct { name: []const u8, args: []const []const u8, output: []const u8, lto: []const u8 };
    for ([_]Refusal{
        .{ .name = "refuse a bare -C lto for a program", .args = &.{ "-O", "-C", "lto" }, .output = "hello", .lto = "fat" },
        .{ .name = "refuse -C lto=thin for a static library", .args = &.{ "-O", "-C", "lto=thin", "--crate-type", "staticlib", "--crate-name", "hello", "-A", "dead_code" }, .output = "libhello.a", .lto = "thin" },
        .{ .name = "refuse -C lto=fat for a cdylib", .args = &.{ "-O", "-C", "lto=fat", "--crate-type", "cdylib", "--crate-name", "hello", "-A", "dead_code" }, .output = "libhello.so", .lto = "fat" },
    }) |case| {
        const refused = addZrustRustc(b, case.name, program, case.args);
        refused.addArg("-o");
        _ = refused.addOutputFileArg(case.output);
        refused.expectStdErrMatch(b.fmt("zrust: `-C lto={s}` is not supported", .{case.lto}));
        refused.expectExitCode(1);
        step.dependOn(&refused.step);
    }
    const library = addZrustRustc(b, "build a library with -C lto=fat", program, &.{ "-O", "-C", "lto=fat", "--crate-type", "rlib", "--crate-name", "hello", "-A", "dead_code" });
    library.addArg("-o");
    _ = library.addOutputFileArg("libhello.rlib");
    library.expectExitCode(0);
    step.dependOn(&library.step);
}

/// Options that change the code or the data rustc asks its backend for and that ZRust does not implement. Compiling
/// without what they ask for would give a program that lacks it and nobody told, so each is refused by its name.
fn addOptionRefusalTests(b: *std.Build, step: *std.Build.Step) void {
    const Refusal = struct { args: []const []const u8, expect: []const u8 };
    for ([_]Refusal{
        .{ .args = &.{ "-C", "target-cpu=native" }, .expect = "zrust: `-C target-cpu=native` is not supported" },
        .{ .args = &.{ "-C", "code-model=large" }, .expect = "zrust: `-C code-model` is not supported" },
        .{ .args = &.{ "-C", "instrument-coverage" }, .expect = "zrust: `-C instrument-coverage` is not supported" },
        .{ .args = &.{ "-C", "profile-generate" }, .expect = "zrust: `-C profile-generate` is not supported" },
        .{ .args = &.{ "-Z", "instrument-mcount" }, .expect = "zrust: `-Z instrument-mcount` is not supported" },
        .{ .args = &.{ "-Z", "sanitizer=address" }, .expect = "zrust: `-Z sanitizer` is not supported" },
    }) |case| {
        const refused = addZrustRustc(b, describe(b, "refuse", "hello.rs", case.args), b.path("tests/run-pass/hello.rs"), case.args);
        refused.addArg("-o");
        _ = refused.addOutputFileArg("hello");
        refused.expectStdErrMatch(case.expect);
        refused.expectExitCode(1);
        step.dependOn(&refused.step);
    }
}

/// `#[linkage = "extern_weak"]` on a foreign static asks for the address of the symbol, or null where nothing defines
/// it, which a plain reference to the symbol is not.
fn addExternWeakTest(b: *std.Build) *std.Build.Step {
    const refused = addZrustRustc(b, "refuse a foreign static with a linkage of its own", b.path("tests/shim-refusals/extern_weak.rs"), &.{ "--edition", "2024", "-o" });
    _ = refused.addOutputFileArg("extern_weak");
    refused.expectStdErrMatch("zrust: the foreign static `zrust_test_missing` has a `#[linkage]`, which is not supported");
    refused.expectExitCode(1);
    return &refused.step;
}

/// The size an emulated thread-local static has in its control variable is the size of its template, no more.
fn addEmulatedTlsTest(b: *std.Build) *std.Build.Step {
    const dump = addZrustRustc(b, "dump emulated_tls.rs with emulated thread-locals", b.path("tests/support/emulated_tls.rs"), &.{ "--edition", "2024", "-Ztls-model=emulated", "--out-dir" });
    dump.setEnvironmentVariable("ZRUST_ZRMIR_ONLY", "1");
    const modules = dump.addOutputDirectoryArg("emulated-tls-zrmir");
    dump.expectStdErrMatch(dump_warning);
    dump.expectExitCode(0);
    const check = b.addSystemCommand(&.{"sh"});
    check.setName("check the size of an emulated thread-local static");
    check.addFileArg(b.path("tests/support/emulated-tls.sh"));
    check.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
    check.addDirectoryArg(modules);
    check.step.dependOn(b.getInstallStep());
    check.has_side_effects = true;
    check.expectStdOutMatch("{ i64 24, i64 8, ptr null, ptr ");
    check.expectExitCode(0);
    return &check.step;
}

fn addZrustRustc(b: *std.Build, name: []const u8, source: std.Build.LazyPath, rustc_args: []const []const u8) *std.Build.Step.Run {
    const zrust = std.Build.Step.Run.create(b, name);
    zrust.addFileArg(b.graph.path(.install_bin, "zrust"));
    zrust.addArg("rustc");
    zrust.step.dependOn(b.getInstallStep());
    zrust.setCwd(b.path("."));
    // Its real inputs (the installed binaries, the sysroot) are invisible to the build graph.
    zrust.has_side_effects = true;
    // Every test program is compiled with LLVM's verifier on: invalid IR is a bug in the lowering, which a build
    // would not notice before LLVM crashes on it or miscompiles.
    zrust.setEnvironmentVariable(verify_env, "1");
    zrust.removeEnvironmentVariable("ZRUST_BACKEND");
    zrust.removeEnvironmentVariable("ZRUST_INCREMENTAL");
    zrust.removeEnvironmentVariable("ZRUST_CODEGEN_TIMES");
    zrust.addFileArg(source);
    zrust.addArgs(rustc_args);
    return zrust;
}

/// Turns LLVM's verifier on in `zrust-codegen`, which is off by default.
const verify_env = "ZRUST_VERIFY_IR";

/// A value of `ZRUST_VERIFY_IR` other than 1, `each` or nothing is a mistake, not a quiet "off".
fn addVerifyValueTest(b: *std.Build, codegen: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName("refuse a ZRUST_VERIFY_IR that is not 1 or each");
    run.setEnvironmentVariable(verify_env, "yes");
    run.addArgs(&.{ "--in", "1.zrmir", "--out", "1.o" });
    run.expectStdErrMatch("zrust-codegen: ZRUST_VERIFY_IR is `yes`; set it to 1 or each, or leave it empty");
    run.expectExitCode(2);
    return &run.step;
}

/// A build as users run it, with the verifier left off, makes the same program as the tests' builds with it on.
fn addUnverifiedBuildTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/hello.rs");
    const zrust = addZrustRustc(b, "zrust hello.rs without IR verification", source, &.{});
    zrust.removeEnvironmentVariable(verify_env);
    zrust.addArg("-o");
    const exe = zrust.addOutputFileArg("hello");
    zrust.expectExitCode(0);
    const run = std.Build.Step.Run.create(b, "run hello.rs built without IR verification");
    run.addFileArg(exe);
    run.expectStdOutEqual("hello\n");
    return &run.step;
}

/// Says how many units rustc's incremental cache and the object cache provided (`ZRUST_CACHE_VERBOSE`).
const cache_verbose_env = "ZRUST_CACHE_VERBOSE";

/// A second compilation of an unchanged crate under `-C incremental` takes every codegen unit's object from the
/// incremental directory, as rustc's own code generators do, and the program it links still works. `hello.rs` is
/// split into six units in an incremental compilation.
fn addIncrementalReuseTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/hello.rs");
    const first = addZrustRustc(b, "zrust hello.rs under -C incremental", source, &.{});
    const incremental = first.addPrefixedOutputDirectoryArg("-Cincremental=", "incremental");
    first.addArg("-o");
    _ = first.addOutputFileArg("hello");
    // A rerun of the test finds the directory of the last one, so only the second compilation's reuse is certain.
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust hello.rs again under -C incremental, reusing every unit", source, &.{});
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addPrefixedDirectoryArg("-Cincremental=", incremental);
    second.addArg("-o");
    const exe = second.addOutputFileArg("hello");
    second.expectStdErrMatch("zrust: hello: reused 6 of 6 codegen units from the incremental cache");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run hello.rs linked from reused objects");
    run.addFileArg(exe);
    run.expectStdOutEqual("hello\n");

    // rustc cannot see the code generator, so objects made by another one are not reused.
    const other = addZrustRustc(b, "zrust hello.rs under -C incremental with another ZRUST_BACKEND, reusing nothing", source, &.{});
    other.setEnvironmentVariable(cache_verbose_env, "1");
    other.setEnvironmentVariable("ZRUST_BACKEND", "llvm");
    other.addPrefixedDirectoryArg("-Cincremental=", incremental);
    other.addArg("-o");
    _ = other.addOutputFileArg("hello");
    other.expectStdErrMatch("zrust: hello: reused 0 of 6 codegen units from the incremental cache");
    other.expectExitCode(0);
    other.step.dependOn(&run.step);
    return &other.step;
}

/// `hello.rs` compiled under `-C incremental` as the crate `hello`, which is what lets the driver choose
/// (`src/incremental.zig`); `expected` is what the compilation says of it.
fn addNamedIncremental(b: *std.Build, name: []const u8, incremental_dir: std.Build.LazyPath, expected: []const u8) *std.Build.Step.Run {
    const zrust = addZrustRustc(b, name, b.path("tests/run-pass/hello.rs"), &.{ "--crate-name", "hello" });
    zrust.setEnvironmentVariable(cache_verbose_env, "1");
    zrust.addPrefixedDirectoryArg("-Cincremental=", incremental_dir);
    zrust.addArg("-o");
    _ = zrust.addOutputFileArg("hello");
    zrust.expectStdErrMatch(expected);
    zrust.expectExitCode(0);
    return zrust;
}

/// A crate the command line names is compiled incrementally only if it was large when it was last compiled. `hello`
/// is, once, with a recorded size that no crate is under; that compilation records its real size, and the next one is
/// not incremental. `ZRUST_INCREMENTAL` overrides the choice both ways and takes nothing but the names of its modes.
/// Not incremental, `hello.rs` is one unit instead of six.
fn addIncrementalChoiceTest(b: *std.Build) *std.Build.Step {
    // The directory outlives the test, and the first compilation replaces the size: every run writes it again.
    const seed = std.Build.Step.Run.create(b, "record a size for hello that no crate is under");
    seed.has_side_effects = true;
    const record = b.fmt("mkdir -p \"$1/{0s}\" && echo {1d} > \"$1/{0s}/hello\"", .{ incremental_choice.sizes_dir, std.math.maxInt(u64) });
    seed.addArgs(&.{ "sh", "-c", record, "sh" });
    const dir = seed.addOutputDirectoryArg("incremental");
    seed.expectExitCode(0);

    const large = addNamedIncremental(b, "zrust hello.rs under -C incremental, recorded as large", dir, "incremental compilation on");
    const small = addNamedIncremental(b, "zrust hello.rs under -C incremental, recorded as small", dir, "incremental compilation off");
    small.step.dependOn(&large.step);

    const always = addNamedIncremental(b, "zrust hello.rs under -C incremental with ZRUST_INCREMENTAL=always", dir, "zrust: hello: reused 6 of 6 codegen units");
    always.setEnvironmentVariable(incremental_choice.mode_env, "always");
    always.step.dependOn(&small.step);
    const never = addNamedIncremental(b, "zrust hello.rs under -C incremental with ZRUST_INCREMENTAL=never", dir, "zrust: hello: reused 0 of 1 codegen units");
    never.setEnvironmentVariable(incremental_choice.mode_env, "never");
    never.step.dependOn(&always.step);

    const refused = addZrustRustc(b, "refuse a ZRUST_INCREMENTAL that is not a mode", b.path("tests/run-pass/hello.rs"), &.{});
    refused.setEnvironmentVariable(incremental_choice.mode_env, "yes");
    refused.expectStdErrMatch("zrust: ZRUST_INCREMENTAL is `yes`; set it to auto, always or never");
    refused.expectExitCode(2);
    refused.step.dependOn(&never.step);
    return &refused.step;
}

/// The name `tests/support/named_export.rs` gives its function, and what the program prints.
const named_export = "zrust_test_named_export";
const named_export_output = "7\n";

/// An executable the driver builds exports no symbol and runs; with rustc's `-Zexport-executable-symbols` it exports
/// the function the program names.
fn addExecutableExportsTest(b: *std.Build) *std.Build.Step {
    const none = addExportsCheck(b, "an executable exports no symbol", &.{}, "test -z \"$(nm -gU \"$1\")\" && \"$1\"");
    const asked = addExportsCheck(
        b,
        "an executable exports its named function under -Zexport-executable-symbols",
        &.{"-Zexport-executable-symbols"},
        "nm -gU \"$1\" | grep -q " ++ named_export ++ " && \"$1\"",
    );
    asked.dependOn(none);
    return asked;
}

/// Builds `tests/support/named_export.rs` as an executable with `rustc_args` and runs `check` on it, a shell script
/// that gets the executable as `$1` and ends by running it.
fn addExportsCheck(b: *std.Build, name: []const u8, rustc_args: []const []const u8, check: []const u8) *std.Build.Step {
    const zrust = addZrustRustc(b, b.fmt("zrust named_export.rs for: {s}", .{name}), b.path("tests/support/named_export.rs"), &.{ "--crate-type", "bin" });
    zrust.addArgs(rustc_args);
    zrust.addArg("-o");
    const executable = zrust.addOutputFileArg("named_export");
    zrust.expectExitCode(0);

    const run = std.Build.Step.Run.create(b, name);
    run.addArgs(&.{ "sh", "-c", check, "sh" });
    run.addFileArg(executable);
    run.expectStdOutEqual(named_export_output);
    return &run.step;
}

/// Cargo sets it for the rustc it runs; the shim removes the objects of earlier compilations only then.
const cargo_crate_env = "CARGO_CRATE_NAME";

/// File names for the output directory of `hello`. `gone` are objects rustc would have named so in an earlier
/// compilation of the crate: a unit and the helpers unit under `-C incremental`, with the suffix of that compilation,
/// and a numbered unit of a compilation without it. `kept` look like them and are not: another crate's output, an
/// output whose stem only starts with `hello`, a unit of a crate with another name.
const stale_objects = struct {
    const unit = "acpu702ax74fdyvz5szig29fq";
    const suffix = "13v6fpm";
    const gone = [_][]const u8{
        "hello." ++ unit ++ "." ++ suffix ++ ".rcgu.o",
        "hello.zrust_atomics." ++ suffix ++ ".rcgu.o",
        "hello.hello.0123456789abcdef-cgu.7.rcgu.o",
    };
    const kept = [_][]const u8{
        "other." ++ unit ++ "." ++ suffix ++ ".rcgu.o",
        "hello.v2." ++ unit ++ "." ++ suffix ++ ".rcgu.o",
        "hello.other.0123456789abcdef-cgu.0.rcgu.o",
    };
    /// Runs in the directory, with the names of the files as its arguments.
    const plant = "mkdir -p \"$1\" && cd \"$1\" && shift && touch \"$@\"";
    const all_there = "cd \"$1\" && shift && ls \"$@\" > /dev/null";
    const none_there = "cd \"$1\" && shift && for name in \"$@\"; do test ! -e \"$name\" || exit 1; done";
};

/// `hello.rs` compiled into `dir` as Cargo's `dev` profile compiles a crate on macOS: with debug information that
/// stays in the object files, which therefore stay beside the executable.
fn addCompileIntoDirectory(b: *std.Build, name: []const u8, dir: std.Build.LazyPath) *std.Build.Step.Run {
    const zrust = addZrustRustc(b, name, b.path("tests/run-pass/hello.rs"), &.{ "--crate-name", "hello", "-g", "-Csplit-debuginfo=unpacked" });
    zrust.addPrefixedDirectoryArg("--out-dir=", dir);
    zrust.expectExitCode(0);
    return zrust;
}

/// `script` run on `dir` and `names` after `after`.
fn addDirectoryCheck(b: *std.Build, name: []const u8, script: []const u8, dir: std.Build.LazyPath, names: []const []const u8, after: *std.Build.Step) *std.Build.Step.Run {
    const check = std.Build.Step.Run.create(b, name);
    check.has_side_effects = true;
    check.addArgs(&.{ "sh", "-c", script, "sh" });
    check.addDirectoryArg(dir);
    check.addArgs(names);
    check.expectExitCode(0);
    check.step.dependOn(after);
    return check;
}

/// A compilation Cargo runs removes the objects earlier compilations of the crate left in its output directory, and
/// no other file; a compilation nobody says Cargo runs removes nothing (`shim/src/stale_objects.rs`). The program
/// still runs afterwards.
fn addStaleObjectsTest(b: *std.Build) *std.Build.Step {
    const names = stale_objects.gone ++ stale_objects.kept;
    const plant = std.Build.Step.Run.create(b, "plant object files of earlier compilations of hello");
    plant.has_side_effects = true;
    plant.addArgs(&.{ "sh", "-c", stale_objects.plant, "sh" });
    const dir = plant.addOutputDirectoryArg("out");
    plant.addArgs(&names);
    plant.expectExitCode(0);

    const alone = addCompileIntoDirectory(b, "zrust hello.rs outside of Cargo, beside objects of earlier compilations", dir);
    alone.removeEnvironmentVariable(cargo_crate_env);
    alone.step.dependOn(&plant.step);
    const untouched = addDirectoryCheck(b, "a compilation outside of Cargo removes no object file", stale_objects.all_there, dir, &names, &alone.step);

    const cargo = addCompileIntoDirectory(b, "zrust hello.rs as Cargo runs it, beside objects of earlier compilations", dir);
    cargo.setEnvironmentVariable(cargo_crate_env, "hello");
    cargo.setEnvironmentVariable(cache_verbose_env, "1");
    cargo.expectStdErrMatch(b.fmt("zrust: hello: removed {d} object files of earlier compilations", .{stale_objects.gone.len}));
    cargo.step.dependOn(&untouched.step);
    const kept = addDirectoryCheck(b, "files that are no objects of hello stay", stale_objects.all_there, dir, &stale_objects.kept, &cargo.step);
    const gone = addDirectoryCheck(b, "the objects of earlier compilations of hello are gone", stale_objects.none_there, dir, &stale_objects.gone, &kept.step);

    const run = addDirectoryCheck(b, "run hello after its old objects were removed", "\"$1/hello\"", dir, &.{}, &gone.step);
    run.expectStdOutEqual("hello\n");
    return &run.step;
}

/// An edit that changes how the crate is split into codegen units (here, a function gains a call, so its unit gains
/// a copy of the callee) still leaves the units it does not touch to be taken from the incremental directory, and the
/// program linked from old and new objects is the edited one. `incremental_edit.rs` is split into sixteen units, three
/// of which the edit changes.
fn addIncrementalEditTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/incremental_edit.rs");
    const first = addZrustRustc(b, "zrust incremental_edit.rs under -C incremental", source, &.{});
    const incremental = first.addPrefixedOutputDirectoryArg("-Cincremental=", "incremental");
    first.addArg("-o");
    _ = first.addOutputFileArg("incremental_edit");
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust incremental_edit.rs edited under -C incremental, reusing the untouched units", source, &.{ "--cfg", "edited" });
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addPrefixedDirectoryArg("-Cincremental=", incremental);
    second.addArg("-o");
    const exe = second.addOutputFileArg("incremental_edit");
    second.expectStdErrMatch("zrust: incremental_edit: reused 13 of 16 codegen units from the incremental cache");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run the edited incremental_edit.rs linked from old and new objects");
    run.addFileArg(exe);
    run.expectStdOutEqual("15\n");
    return &run.step;
}
/// The object cache of the test below, relative to the repository the compilations run in. It outlives the test, so
/// only the second compilation's hits are certain; a new `zrust-codegen` makes new keys, and the size limit keeps the
/// directory small.
const object_cache_test_dir = ".zig-cache/zrust-object-cache-test";
const object_cache_test_max_mib = "1";

/// A second compilation of the same crate with `ZRUST_OBJECT_CACHE` copies both of its objects (its one unit and the
/// allocator module) out of the cache instead of running LLVM, and the program it links still works.
fn addObjectCacheTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/hello.rs");
    const first = addZrustRustc(b, "zrust hello.rs with an empty ZRUST_OBJECT_CACHE", source, &.{});
    first.setEnvironmentVariable("ZRUST_BACKEND", "llvm");
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE", object_cache_test_dir);
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    first.addArg("-o");
    _ = first.addOutputFileArg("hello");
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust hello.rs again, every object from ZRUST_OBJECT_CACHE", source, &.{});
    second.setEnvironmentVariable("ZRUST_BACKEND", "llvm");
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE", object_cache_test_dir);
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addArg("-o");
    const exe = second.addOutputFileArg("hello");
    second.expectStdErrMatch("zrust-codegen: object cache: 2 hits, 0 misses");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run hello.rs linked from cached objects");
    run.addFileArg(exe);
    run.expectStdOutEqual("hello\n");
    return &run.step;
}

/// `ZRUST_CACHE_VERBOSE` naming a file sends the report of the caches there. What the code generator says about the
/// object cache is part of it, for a build that streams its modules as for one that writes them out.
fn addCacheReportFileTest(b: *std.Build) *std.Build.Step {
    const run = b.addSystemCommand(&.{ "sh", "-c",
        \\set -eu
        \\work=$(mktemp -d)
        \\trap 'rm -rf "$work"' EXIT
        \\export ZRUST_OBJECT_CACHE="$work/cache" ZRUST_CACHE_VERBOSE="$work/report"
        \\"$1" rustc "$2" --out-dir "$work" 2>"$work/stderr"
        \\cat "$work/report"
        \\if grep 'object cache:' "$work/stderr"; then echo "the report went to the standard error"; fi
    , "sh" });
    run.setName("write the object cache's report to the file ZRUST_CACHE_VERBOSE names");
    run.addFileArg(b.graph.path(.install_bin, "zrust"));
    run.addFileArg(b.path("tests/run-pass/hello.rs"));
    run.step.dependOn(b.getInstallStep());
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.expectStdOutMatch("zrust-codegen: object cache:");
    run.expectExitCode(0);
    return &run.step;
}

/// Two copies of a tiny crate share `ZRUST_CRATE_CACHE`; the second rustc restores the outputs
/// and does not run rustc (`docs/WORKSPACE_CACHE.md`).
fn addCrateCacheWorktreeTest(b: *std.Build) *std.Build.Step {
    const run = b.addSystemCommand(&.{"python3"});
    run.setName("two checkouts hit ZRUST_CRATE_CACHE");
    run.addArgs(&.{"-B"});
    run.addFileArg(b.path("scripts/test_crate_cache.py"));
    run.addFileArg(b.graph.path(.install_bin, "zrust-rustc"));
    run.step.dependOn(b.getInstallStep());
    run.has_side_effects = true;
    run.expectExitCode(0);
    return &run.step;
}

/// The object cache of the test below, apart from the others so that none trims another's entries.
const optimized_object_cache_test_dir = ".zig-cache/zrust-object-cache-optimized-test";

/// Under `ZRUST_ZJIT_VERBOSE` the cache keeps only what is LLVM's from the start, which is told from the optimization
/// level of a module before it is decoded: of the binary module of a build too, not only of a JSON dump. Every object
/// of an optimized build is such a module.
fn addOptimizedObjectCacheTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/hello.rs");
    const first = addZrustRustc(b, "zrust hello.rs -O under ZRUST_ZJIT_VERBOSE with an empty ZRUST_OBJECT_CACHE", source, &.{"-O"});
    first.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "1");
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE", optimized_object_cache_test_dir);
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    first.addArg("-o");
    _ = first.addOutputFileArg("hello");
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust hello.rs -O under ZRUST_ZJIT_VERBOSE again, every object from ZRUST_OBJECT_CACHE", source, &.{"-O"});
    second.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "1");
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE", optimized_object_cache_test_dir);
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addArg("-o");
    const exe = second.addOutputFileArg("hello");
    second.expectStdErrMatch("zrust-codegen: object cache: 2 hits, 0 misses");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run hello.rs -O linked from cached objects");
    run.addFileArg(exe);
    run.expectStdOutEqual("hello\n");
    return &run.step;
}

/// What a `zrust-codegen` without its LLVM half says of whatever needs it.
const llvm_half = "the LLVM half of zrust-codegen";

/// `zrust-codegen` loads its LLVM half (`src/codegen_llvm.zig`) when something needs LLVM and not before. A copy of
/// the program with no `lib` directory beside its own has no LLVM half to load: what it still does, it does without
/// LLVM, and what needs LLVM names the file that is missing.
fn addLlvmOnDemandTests(
    b: *std.Build,
    step: *std.Build.Step,
    codegen: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
) void {
    // Laid out as an install is, the program in `bin`, but with no `lib`.
    const lone = b.addWriteFiles().addCopyFile(codegen.getEmittedBin(), "bin/zrust-codegen");

    // A program zjit compiles all of (`zjit: strict`), as the modules of an unoptimized build.
    const dump = addZrustRustc(b, "dump enums.rs for a zrust-codegen without its LLVM half", b.path("tests/run-pass/enums.rs"), &.{});
    dump.setEnvironmentVariable("ZRUST_ZRMIR_ONLY", "1");
    dump.addArg("--out-dir");
    const modules = dump.addOutputDirectoryArg("zrmir");
    dump.expectStdErrMatch(dump_warning);
    dump.expectExitCode(0);

    // Every module of the dump, one launch each, into an object file beside it in the third argument.
    const compile_each =
        \\set -e
        \\for module in "$2"/*.zrmir; do
        \\  "$1" --in "$module" --out "$3/$(basename "$module").o"
        \\  test -s "$3/$(basename "$module").o"
        \\done
    ;
    const Case = struct {
        name: []const u8,
        backend: ?[]const u8 = null,
        object_cache: bool = false,
        /// What the standard error must say; nothing is expected of it otherwise.
        stderr: ?[]const u8 = null,
        /// Exact versioned per-process summary for the single-unit audit fixture.
        audit: ?[]const u8 = null,
        /// Whether to print the internal decode/lower/isel/write breakdown.
        times: bool = false,
        exit_code: u8,
    };
    for ([_]Case{
        .{ .name = "compile an unoptimized build without loading LLVM", .exit_code = 0 },
        .{
            .name = "audit strict native compilation without LLVM library",
            .backend = "zjit",
            .audit = "zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0",
            .exit_code = 0,
        },
        .{
            .name = "audit LLVM provider request even when its library is missing",
            .backend = "llvm",
            .stderr = ".zrmir: cannot load ",
            .audit = "zrust-backend-audit-v1: success=0 units=1 native=0 cache=0 llvm_load=1 llvm_compile=1 llvm_helpers=0 llvm_inspect=0 llvm_version=0",
            .exit_code = 1,
        },
        .{
            .name = "name the missing LLVM half when a module needs LLVM",
            .backend = "llvm",
            .stderr = ".zrmir: cannot load ",
            .exit_code = 1,
        },
        .{
            .name = "cache auto native objects without the LLVM half",
            .object_cache = true,
            .exit_code = 0,
        },
        .{
            .name = "report internal codegen times when asked",
            .times = true,
            .exit_code = 0,
        },
    }) |case| {
        const run = std.Build.Step.Run.create(b, case.name);
        run.addArgs(&.{ "sh", "-c", compile_each, "sh" });
        run.addFileArg(lone);
        run.addDirectoryArg(modules);
        _ = run.addOutputDirectoryArg("objects");
        if (case.backend) |backend| run.setEnvironmentVariable("ZRUST_BACKEND", backend) else run.removeEnvironmentVariable("ZRUST_BACKEND");
        if (case.object_cache) {
            run.setEnvironmentVariable("ZRUST_OBJECT_CACHE", missing_half_object_cache_test_dir);
        } else {
            run.removeEnvironmentVariable("ZRUST_OBJECT_CACHE");
        }
        if (case.stderr) |text| {
            run.expectStdErrMatch(text);
            run.expectStdErrMatch(llvm_half);
        } else if (case.audit == null and !case.times) {
            run.expectStdErrEqual("");
        }
        if (case.audit) |report| {
            run.setEnvironmentVariable("ZRUST_BACKEND_AUDIT", "1");
            run.expectStdErrMatch(report);
        } else {
            run.removeEnvironmentVariable("ZRUST_BACKEND_AUDIT");
        }
        if (case.times) {
            run.setEnvironmentVariable("ZRUST_CODEGEN_TIMES", "1");
            run.expectStdErrMatch("zrust-codegen-times-v1:");
            run.expectStdErrMatch("decode_ms=");
            run.expectStdErrMatch("isel_ms=");
        } else {
            run.removeEnvironmentVariable("ZRUST_CODEGEN_TIMES");
        }
        run.expectExitCode(case.exit_code);
        step.dependOn(&run.step);
    }

    const lone_cache = b.addSystemCommand(&.{"sh"});
    lone_cache.addFileArg(b.path("tests/support/native-cache-lone.sh"));
    lone_cache.addFileArg(lone);
    lone_cache.addDirectoryArg(modules);
    lone_cache.has_side_effects = true;
    lone_cache.expectStdOutMatch("lone strict native cache ok");
    lone_cache.expectExitCode(0);
    b.step("test-native-cache-lone", "Check strict native caching with no LLVM half").dependOn(&lone_cache.step);
    step.dependOn(&lone_cache.step);

    const segregation = b.addSystemCommand(&.{"sh"});
    segregation.addFileArg(b.path("tests/support/cache-provider-segregation.sh"));
    segregation.addFileArg(b.graph.path(.install_bin, "zrust"));
    segregation.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
    segregation.addFileArg(b.path("tests/zjit-refusals/variadic_call.rs"));
    segregation.step.dependOn(b.getInstallStep());
    segregation.has_side_effects = true;
    segregation.expectStdErrMatch(dump_warning);
    segregation.expectStdOutMatch("cache provider segregation ok");
    segregation.expectExitCode(0);
    b.step("test-cache-provider-segregation", "Ensure mixed cached objects never satisfy strict native lowering").dependOn(&segregation.step);
    step.dependOn(&segregation.step);

    if (b.graph.host.result.os.tag != .windows) {
        const api_reuse = b.addSystemCommand(&.{"sh"});
        api_reuse.addFileArg(b.path("tests/support/upstream-api-reuse.sh"));
        api_reuse.addFileArg(b.graph.path(.install_bin, "zrust"));
        api_reuse.addFileArg(b.path("tests/support/upstream_api_dep.rs"));
        api_reuse.addFileArg(b.path("tests/support/upstream_api_main.rs"));
        api_reuse.step.dependOn(b.getInstallStep());
        api_reuse.has_side_effects = true;
        api_reuse.expectStdOutMatch("upstream api reuse ok");
        api_reuse.expectExitCode(0);
        b.step("test-upstream-api-reuse", "Keep the units of a dependent crate after a new public item upstream").dependOn(&api_reuse.step);
        step.dependOn(&api_reuse.step);
    }

    if (b.graph.host.result.os.tag == .macos) {
        const salt_memo = b.addSystemCommand(&.{"sh"});
        salt_memo.addFileArg(b.path("tests/support/salt-memo.sh"));
        salt_memo.addFileArg(b.graph.path(.install_bin, "zrust"));
        salt_memo.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
        salt_memo.addFileArg(b.path("tests/zjit-refusals/variadic_call.rs"));
        salt_memo.step.dependOn(b.getInstallStep());
        salt_memo.has_side_effects = true;
        salt_memo.expectStdErrMatch(dump_warning);
        salt_memo.expectStdOutMatch("salt memo ok");
        salt_memo.expectExitCode(0);
        b.step("test-salt-memo", "Recall cache salts only while the files and environment they came from are unchanged").dependOn(&salt_memo.step);
        step.dependOn(&salt_memo.step);
    }

    const lone_version = std.Build.Step.Run.create(b, "name the missing LLVM half for --version");
    lone_version.addFileArg(lone);
    lone_version.addArg("--version");
    lone_version.expectStdErrMatch("zrust-codegen: cannot load ");
    lone_version.expectStdErrMatch(llvm_half);
    lone_version.expectExitCode(1);
    step.dependOn(&lone_version.step);

    const installed_version = std.Build.Step.Run.create(b, "print the version of the LLVM the installed zrust-codegen loads");
    installed_version.addFileArg(b.graph.path(.install_bin, "zrust-codegen"));
    installed_version.step.dependOn(b.getInstallStep());
    installed_version.has_side_effects = true;
    installed_version.addArg("--version");
    installed_version.expectStdOutMatch("(LLVM " ++ llvm_major ++ ".");
    installed_version.expectExitCode(0);
    step.dependOn(&installed_version.step);

    // A library under the name of the LLVM half that is not the one this `zrust-codegen` was built with is refused
    // before any of it is called but the question of what it is.
    const Other = struct { name: []const u8, says_identity: bool, stderr: []const u8 };
    for ([_]Other{
        .{
            .name = "refuse the LLVM half of another build",
            .says_identity = true,
            .stderr = "is `zrust-codegen-llvm of another build`, and this zrust-codegen needs `zrust-codegen-llvm ",
        },
        .{
            .name = "refuse a library that is not the LLVM half",
            .says_identity = false,
            .stderr = "is not " ++ llvm_half ++ ": it has no `zrust_codegen_llvm_identity`",
        },
    }) |other| {
        const options = b.addOptions();
        options.addOption(bool, "says_identity", other.says_identity);
        const library = b.addLibrary(.{
            .name = codegen_llvm_name,
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/support/other_codegen_llvm.zig"),
                .target = target,
                .optimize = .safe,
            }),
        });
        library.root_module.addOptions("options", options);
        // The program in `bin` and this library in `lib`, under the name of the LLVM half.
        const tree = b.addWriteFiles();
        const program = tree.addCopyFile(codegen.getEmittedBin(), "bin/zrust-codegen");
        _ = tree.addCopyFile(library.getEmittedBin(), b.fmt("lib/{s}{s}{s}", .{
            target.result.libPrefix(), codegen_llvm_name, target.result.dynamicLibSuffix(),
        }));
        const run = std.Build.Step.Run.create(b, other.name);
        run.addFileArg(program);
        run.addArg("--version");
        run.expectStdErrMatch(other.stderr);
        run.expectExitCode(1);
        step.dependOn(&run.step);
    }
}

/// The object cache the test of a missing LLVM half names. Native entries remain usable.
const missing_half_object_cache_test_dir = ".zig-cache/zrust-object-cache-missing-half-test";

/// The object cache of the zjit test below, apart from the LLVM one so that neither trims the other's entries.
const zjit_object_cache_test_dir = ".zig-cache/zrust-object-cache-zjit-test";
/// What `tests/run-pass/atomics.rs` prints last, after its threads.
const atomics_last_line = "threads 80000\n";

/// What zjit writes is cached too, atomics included: a second compilation of `atomics.rs` takes both objects from
/// the cache, and the helpers its atomics call are still written (`fetchedHelpers`), or the program would not link.
fn addZjitObjectCacheTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/atomics.rs");
    const first = addZrustRustc(b, "zrust atomics.rs with zjit and an empty ZRUST_OBJECT_CACHE", source, &.{});
    first.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE", zjit_object_cache_test_dir);
    first.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    first.addArg("-o");
    _ = first.addOutputFileArg("atomics");
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust atomics.rs with zjit again, every object from ZRUST_OBJECT_CACHE", source, &.{});
    second.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE", zjit_object_cache_test_dir);
    second.setEnvironmentVariable("ZRUST_OBJECT_CACHE_MAX_MB", object_cache_test_max_mib);
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addArg("-o");
    const exe = second.addOutputFileArg("atomics");
    second.expectStdErrMatch("zrust-codegen: object cache: 2 hits, 0 misses");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run atomics.rs linked from cached zjit objects");
    run.addFileArg(exe);
    run.expectStdOutMatch(atomics_last_line);
    return &run.step;
}

/// A library the runner cannot load is named with `dlopen`'s own reason. It is loaded on a thread of its own, whose copy
/// of that reason goes when the thread ends; the runner keeps the text. The library comes first even when an object
/// cannot be linked either.
fn addJitDylibFailureTest(b: *std.Build, with_missing_object: bool) *std.Build.Step {
    const run = std.Build.Step.Run.create(b, if (with_missing_object)
        "zrust-jit names a library it cannot load before an object it cannot read"
    else
        "zrust-jit names a library it cannot load with dlopen's reason");
    run.addArgs(&.{
        "sh", "-ec",
        \\d=$(mktemp -d)
        \\trap 'rm -r "$d"' EXIT
        \\{ [ "$2" = no ] || echo "object $d/missing.o"; echo "dylib $d/libzrust-missing.dylib"; } > "$d/manifest"
        \\"$1" "$d/manifest" 2>&1 | sed "s|$d|DIR|g"
        ,
        "sh",
    });
    run.addFileArg(b.graph.path(.install_bin, "zrust-jit"));
    run.addArg(if (with_missing_object) "yes" else "no");
    run.step.dependOn(b.getInstallStep());
    run.expectStdOutMatch("zrust-jit: cannot load `DIR/libzrust-missing.dylib`: dlopen(DIR/libzrust-missing.dylib");
    run.expectExitCode(0);
    return &run.step;
}

/// A program of `tests/jit/` built in JIT mode, into several codegen units, and run through the launcher
/// `zrust-jit-ld` wrote with the arguments `one two`.
fn addJitModeTest(b: *std.Build, comptime name: []const u8, extra: []const []const u8, stdout: []const u8) *std.Build.Step {
    const compile = addZrustRustc(b, "zrust " ++ name ++ " in JIT mode", b.path("tests/jit/" ++ name), &.{
        "--edition=2021", "-Cprefer-dynamic", "-Ccodegen-units=8",
    });
    compile.addArgs(extra);
    compile.addPrefixedFileArg("-Clinker=", b.graph.path(.install_bin, "zrust-jit-ld"));
    compile.addArg("-o");
    const launcher = compile.addOutputFileArg("runner's " ++ name[0 .. name.len - ".rs".len]);
    compile.expectExitCode(0);

    const run = std.Build.Step.Run.create(b, "run " ++ name ++ " through zrust-jit");
    run.addFileArg(launcher);
    run.addArgs(&.{ "one", "two" });
    run.expectStdOutEqual(stdout);

    // Cargo copies the launcher away from the objects it keeps; a debugger runs `zrust-jit <launcher>` on the copy.
    const moved = std.Build.Step.Run.create(b, "run " ++ name ++ " through zrust-jit from a copy of its launcher");
    moved.addArgs(&.{
        "sh", "-ec",
        \\d=$(mktemp -d)
        \\trap 'rm -r "$d"' EXIT
        \\cp "$2" "$d/manifest"
        \\mkdir "$d/manifest.jit"
        \\touch "$d/manifest.jit/manifest"
        \\"$1" "$d/manifest" one two
        ,
        "sh",
    });
    moved.addFileArg(b.graph.path(.install_bin, "zrust-jit"));
    moved.addFileArg(launcher);
    moved.step.dependOn(b.getInstallStep());
    moved.expectStdOutEqual(stdout);
    moved.step.dependOn(&run.step);
    return &moved.step;
}

/// Units reused under `-C incremental` call the atomic helpers of the previous session: a second compilation of
/// `atomics.rs` compiles only its allocator module, keeps the helpers (`--helpers-from`), and links.
fn addIncrementalHelpersTest(b: *std.Build) *std.Build.Step {
    const source = b.path("tests/run-pass/atomics.rs");
    const first = addZrustRustc(b, "zrust atomics.rs under -C incremental", source, &.{});
    first.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    const incremental = first.addPrefixedOutputDirectoryArg("-Cincremental=", "incremental");
    first.addArg("-o");
    _ = first.addOutputFileArg("atomics");
    first.expectExitCode(0);

    const second = addZrustRustc(b, "zrust atomics.rs again under -C incremental, reusing every unit", source, &.{});
    second.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    second.setEnvironmentVariable(cache_verbose_env, "1");
    second.addPrefixedDirectoryArg("-Cincremental=", incremental);
    second.addArg("-o");
    const exe = second.addOutputFileArg("atomics");
    second.expectStdErrMatch("zrust: atomics: reused ");
    second.expectExitCode(0);
    second.step.dependOn(&first.step);

    const run = std.Build.Step.Run.create(b, "run atomics.rs linked from reused objects and kept helpers");
    run.addFileArg(exe);
    run.expectStdOutMatch(atomics_last_line);
    return &run.step;
}

/// The installed `zrust-rustc`, which Cargo runs as its RUSTC.
fn addRustcNamed(b: *std.Build, name: []const u8) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, name);
    run.addFileArg(b.graph.path(.install_bin, "zrust-rustc"));
    run.step.dependOn(b.getInstallStep());
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.addFileArg(b.path("tests/run-pass/hello.rs"));
    return run;
}

/// `zrust-rustc` is `zrust rustc`, and runs the pinned nightly whatever toolchain the environment selects: it starts
/// that nightly's rustc by path, so `RUSTUP_TOOLCHAIN` (which outranks rust-toolchain.toml) changes nothing.
fn addRustcNameTest(b: *std.Build) *std.Build.Step {
    const zrust = addRustcNamed(b, "zrust-rustc hello.rs with another toolchain selected");
    zrust.setEnvironmentVariable("RUSTUP_TOOLCHAIN", "stable");
    zrust.addArg("-o");
    const exe = zrust.addOutputFileArg("hello");
    zrust.expectExitCode(0);
    const run = std.Build.Step.Run.create(b, "run hello.rs built by zrust-rustc");
    run.addFileArg(exe);
    run.expectStdOutEqual("hello\n");
    return &run.step;
}

/// A rustc that is not there is reported by its path.
fn addMissingRustcTest(b: *std.Build) *std.Build.Step {
    const zrust = addRustcNamed(b, "report a ZRUST_RUSTC that does not exist");
    zrust.setEnvironmentVariable("ZRUST_RUSTC", "/nonexistent/rustc");
    zrust.expectStdErrMatch("zrust: cannot run `/nonexistent/rustc`: FileNotFound");
    zrust.expectExitCode(2);
    return &zrust.step;
}

/// What the shim says when it has written the ZRMIR and stops there.
const dump_warning = "warning: zrust: only ZRMIR was asked for, nothing is compiled or linked";

/// Dumps the ZRMIR of a crate through the installed driver. `zrust-codegen` has to read back every codegen unit before
/// the shim reports success: a pass means the encoder and the decoder agree on all of them, whether or not the code
/// generator can compile them yet.
fn addDumpTest(b: *std.Build, source: std.Build.LazyPath, rustc_args: []const []const u8) *std.Build.Step {
    const zrust = addZrustRustc(b, describe(b, "dump", source.getDisplayName(), rustc_args), source, rustc_args);
    zrust.setEnvironmentVariable("ZRUST_ZRMIR_ONLY", "1");
    zrust.addArg("--out-dir");
    _ = zrust.addOutputDirectoryArg("zrmir");

    zrust.expectStdErrMatch(dump_warning);
    zrust.expectStdErrMatch("= note: wrote ");
    zrust.expectExitCode(0);
    return &zrust.step;
}

fn describe(b: *std.Build, verb: []const u8, name: []const u8, rustc_args: []const []const u8) []const u8 {
    const args = std.mem.join(b.allocator, " ", rustc_args) catch @panic("OOM");
    return b.fmt("{s} {s}{s}{s}", .{ verb, name, if (args.len == 0) "" else " ", args });
}

/// Builds a program with zrust, with and without optimizations, runs it and compares what it does with its header.
/// Stock rustc builds the same program once: a header it disagrees with is wrong about Rust, not about zrust.
fn addRunPassTests(b: *std.Build, step: *std.Build.Step, program: *const Program) void {
    const stem = std.fs.path.stem(program.name);

    const reference = addRustCommand(b, &.{"rustc"});
    reference.setName(describe(b, "rustc", program.name, program.rustc_flags));
    reference.setCwd(b.path("."));
    reference.addFileArg(program.source);
    reference.addArgs(program.rustc_flags);
    // Only the behaviour of the reference is compared; its lints would show up as noise in the test output.
    reference.addArgs(&.{ "--cap-lints", "allow" });
    reference.addArg("-o");
    const reference_exe = reference.addOutputFileArg(stem);
    reference.expectExitCode(0);
    // A panic reaches the program's own handler, and the handler of such a test aborts.
    const end: std.process.Child.Term = if (program.panics) .{ .signal = .ABRT } else .{ .exited = program.exit_code };
    step.dependOn(addRun(b, b.fmt("run {s} (rustc)", .{program.name}), reference_exe, program, end));

    if (program.unsupported) {
        // The marker has to go when the program starts to compile: a test nobody runs proves nothing.
        const zrust = addZrustRustc(b, b.fmt("refuse {s}", .{program.name}), program.source, program.rustc_flags);
        zrust.addArg("-o");
        _ = zrust.addOutputFileArg(stem);
        zrust.expectStdErrMatch(" is not supported yet");
        zrust.expectExitCode(1);
        step.dependOn(&zrust.step);
        return;
    }

    for ([_][]const []const u8{ &.{}, &.{"-O"} }) |variant| {
        const rustc_args = concat(b, program.rustc_flags, variant);
        // An unoptimized build goes through zjit wherever it can; `zjit: strict` takes away the fallback to LLVM.
        const strict = program.zjit_strict and variant.len == 0;
        const verb = if (strict) "zrust (zjit)" else "zrust";
        const zrust = addZrustRustc(b, describe(b, verb, program.name, rustc_args), program.source, rustc_args);
        if (strict) zrust.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
        zrust.addArg("-o");
        const exe = zrust.addOutputFileArg(stem);
        zrust.expectExitCode(0);
        step.dependOn(addRun(b, describe(b, "run", program.name, variant), exe, program, end));
    }
}

/// Writes the object file of a `zjit: strict` program with zjit and has LLVM's tools read all of it: the headers,
/// sections, symbols and relocations, and the code. Linking and running it is the run-pass test.
fn addZjitObjectTest(b: *std.Build, program: *const Program, llvm_bin_dir: []const u8) *std.Build.Step {
    const stem = std.fs.path.stem(program.name);
    const rustc_args = concat(b, program.rustc_flags, &.{ "--emit=obj", "-C", "codegen-units=1" });
    const zrust = addZrustRustc(b, describe(b, "zrust (zjit)", program.name, rustc_args), program.source, rustc_args);
    zrust.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    // The object is named after its codegen unit, as rustc names it, in the directory it is asked for.
    zrust.addArg("--out-dir");
    const objects = zrust.addOutputDirectoryArg(b.fmt("{s}-objects", .{stem}));
    zrust.expectExitCode(0);

    // A shell finds the one object by its extension; the tools read all of it.
    const tools = b.fmt(
        \\set -e
        \\for object in "$1"/*.o; do
        \\  "{0s}/llvm-readobj" --file-headers --sections --symbols --relocations "$object"
        \\  "{0s}/llvm-objdump" --disassemble --reloc "$object" > /dev/null
        \\done
    , .{llvm_bin_dir});
    const check = std.Build.Step.Run.create(b, b.fmt("llvm-readobj and llvm-objdump {s} (zjit)", .{stem}));
    check.addArgs(&.{ "sh", "-c", tools, "sh" });
    check.addDirectoryArg(objects);
    // A symbol the program defines, which the tool finds only by reading the symbol table to its end.
    check.expectStdOutMatch("main");
    check.expectExitCode(0);
    return &check.step;
}

/// The program of `tests/run-pass` whose functions the tests of linkage names know by name.
const linkage_names_program = "linkage_names.rs";

/// A subprogram of a function the module has a symbol for refers to that symbol for its mangled name, and any other
/// spells the name out. Checked from end to end on one program, with and without optimizations: in the debug info LLVM
/// writes, where every function with code has to be at the symbol its description names; in the dump, which has to
/// hold both forms; and in the objects, which must not depend on the names of types, which a build does not send.
fn addLinkageNameTests(b: *std.Build, step: *std.Build.Step, program: *const Program, llvm_bin_dir: []const u8) void {
    const stem = std.fs.path.stem(program.name);
    for ([_][]const []const u8{ &.{}, &.{"-O"} }) |variant| {
        const optimized = variant.len != 0;
        const rustc_args = concat(b, program.rustc_flags, variant);
        const object_args = concat(b, rustc_args, &.{ "--emit=obj", "-C", "codegen-units=1" });

        // Only LLVM's debug info has a linkage name: zjit describes a function under its symbol alone.
        const llvm = addZrustRustc(b, describe(b, "zrust (LLVM)", program.name, object_args), program.source, object_args);
        llvm.setEnvironmentVariable("ZRUST_BACKEND", "llvm");
        llvm.addArg("--out-dir");
        const llvm_objects = llvm.addOutputDirectoryArg(b.fmt("{s}-llvm-objects", .{stem}));
        llvm.expectExitCode(0);
        const names = std.Build.Step.Run.create(b, describe(b, "check the linkage names in the debug info of", program.name, variant));
        names.addArg("sh");
        names.addFileArg(b.path("tests/support/linkage-names.sh"));
        names.addArg(llvm_bin_dir);
        names.addDirectoryArg(llvm_objects);
        // A v0 name begins with `_R`. Each of these has code, at the symbol of its linkage name.
        names.expectStdOutMatch("code plain _R");
        names.expectStdOutMatch("code generic<u8> _R");
        names.expectStdOutMatch("code generic<u64> _R");
        names.expectStdOutMatch("code zrust_test_unmangled (its only name)");
        // Inlined away either way: by LLVM, which had its symbol to refer to, or before the shim saw it.
        names.expectStdOutMatch("inlined inlined _R");
        names.expectExitCode(0);
        step.dependOn(&names.step);

        const dump = addZrustRustc(b, describe(b, "dump for its linkage names", program.name, rustc_args), program.source, rustc_args);
        dump.setEnvironmentVariable("ZRUST_ZRMIR_ONLY", "1");
        dump.addArg("--out-dir");
        const modules = dump.addOutputDirectoryArg(b.fmt("{s}-zrmir", .{stem}));
        // Said on the standard error, which a step that expects nothing of it would show as if something went wrong.
        dump.expectStdErrMatch(dump_warning);
        dump.expectExitCode(0);
        const forms = std.Build.Step.Run.create(b, describe(b, "check the forms of the linkage names of", program.name, variant));
        // The start of every subprogram in the dump: its name and the form of its linkage name.
        const subprograms =
            \\cat "$1"/*.zrmir | grep -o '"name":"[^"]*","linkage_name":{"[a-z]*"'
        ;
        forms.addArgs(&.{ "sh", "-c", subprograms, "sh" });
        forms.addDirectoryArg(modules);
        forms.expectStdOutMatch(linkageNameForm(b, "plain", .symbol));
        forms.expectStdOutMatch(linkageNameForm(b, "generic<u8>", .symbol));
        forms.expectStdOutMatch(linkageNameForm(b, "generic<u64>", .symbol));
        forms.expectStdOutMatch(linkageNameForm(b, "zrust_test_unmangled", .symbol));
        // Optimizing, rustc inlines the function in MIR and the module has neither its code nor its symbol.
        forms.expectStdOutMatch(linkageNameForm(b, "inlined", if (optimized) .text else .symbol));
        forms.expectExitCode(0);
        step.dependOn(&forms.step);

        // The same build twice: as a build is, over a binary stream without the names of types, and keeping its
        // ZRMIR, which is then JSON with every name printed.
        const plain = addZrustRustc(b, describe(b, "zrust", program.name, object_args), program.source, object_args);
        plain.addArg("--out-dir");
        const plain_objects = plain.addOutputDirectoryArg(b.fmt("{s}-objects", .{stem}));
        plain.expectExitCode(0);
        const kept = addZrustRustc(b, describe(b, "zrust (ZRUST_KEEP_ZRMIR=1)", program.name, object_args), program.source, object_args);
        kept.setEnvironmentVariable("ZRUST_KEEP_ZRMIR", "1");
        kept.addArg("--out-dir");
        const kept_objects = kept.addOutputDirectoryArg(b.fmt("{s}-kept-objects", .{stem}));
        kept.expectExitCode(0);
        const same = std.Build.Step.Run.create(b, describe(b, "compare the objects with and without the names of types of", program.name, variant));
        same.addArg("sh");
        same.addFileArg(b.path("tests/support/same-objects.sh"));
        same.addDirectoryArg(plain_objects);
        same.addDirectoryArg(kept_objects);
        same.expectStdOutMatch(" objects are the same with every type named");
        same.expectExitCode(0);
        step.dependOn(&same.step);
    }
}

const LinkageNameForm = enum { symbol, text };

/// How a dump begins the subprogram of the function: its name, and the form of its linkage name.
fn linkageNameForm(b: *std.Build, function: []const u8, form: LinkageNameForm) []const u8 {
    return b.fmt("\"name\":\"{s}\",\"linkage_name\":{{\"{s}\"", .{ function, @tagName(form) });
}

/// A refusal that names a type: a build sends the code generator no name of a type, the code generator writes a
/// placeholder where a report names one, and the shim puts the name there, both in the report of a unit that fails the
/// build and in that of one zjit refuses.
fn addNamedRefusalTests(b: *std.Build, step: *std.Build.Step) void {
    const simd = b.path("tests/zjit-refusals/simd_by_value.rs");
    const simd_refusal = "passing `std::simd::Simd<f32, 2>`, which is not a scalar, directly is not supported by zjit";
    const named_strict = addZrustRustc(b, "name the type of a refusal that fails the build", simd, &.{});
    named_strict.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    named_strict.addArg("-o");
    _ = named_strict.addOutputFileArg("simd_by_value");
    named_strict.expectStdErrMatch(simd_refusal);
    named_strict.expectExitCode(1);
    step.dependOn(&named_strict.step);

    const named_report = addZrustRustc(b, "name the type of a refusal under ZRUST_ZJIT_VERBOSE=2", simd, &.{});
    named_report.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "2");
    named_report.addArg("-o");
    _ = named_report.addOutputFileArg("simd_by_value");
    named_report.expectStdErrMatch("LLVM, zjit refused it: ");
    named_report.expectStdErrMatch(simd_refusal);
    named_report.expectExitCode(0);
    const named_log = named_report.captureStdErr(.{});
    const no_placeholder = std.Build.Step.Run.create(b, "check that no type name placeholder reaches the user");
    no_placeholder.addArgs(&.{ "sh", "-c", "! grep -q '<<zrust-type ' \"$1\"", "sh" });
    no_placeholder.addFileArg(named_log);
    no_placeholder.expectExitCode(0);
    step.dependOn(&no_placeholder.step);
}

/// zjit refuses with a named reason: under `ZRUST_BACKEND=zjit` that is the error, and by default LLVM takes over.
fn addZjitRefusalTests(b: *std.Build, step: *std.Build.Step, arch: std.Target.Cpu.Arch) void {
    // zjit makes no C-variadic calls, but for those of integers alone on Apple ARM64.
    const refused = b.path("tests/zjit-refusals/variadic_call.rs");
    const flags: []const []const u8 = &.{};
    const strict = addZrustRustc(b, "refuse a C-variadic call of a float under ZRUST_BACKEND=zjit", refused, flags);
    strict.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    strict.addArg("-o");
    _ = strict.addOutputFileArg("variadic_call");
    strict.expectStdErrMatch("a C-variadic function is not supported by zjit");
    strict.expectExitCode(1);
    step.dependOn(&strict.step);

    const volatile_fill = addZrustRustc(b, "refuse a volatile fill of memory under ZRUST_BACKEND=zjit", b.path("tests/zjit-refusals/volatile_set_memory.rs"), flags);
    volatile_fill.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    volatile_fill.addArg("-o");
    _ = volatile_fill.addOutputFileArg("volatile_set_memory");
    volatile_fill.expectStdErrMatch("the intrinsic `volatile_set_memory` is not supported by zjit");
    volatile_fill.expectExitCode(1);
    step.dependOn(&volatile_fill.step);

    // The initializer section takes function pointers alone.
    for ([_]bool{ false, true }) |pointer| {
        const name = if (pointer) "initializer_data_pointer" else "initializer_data";
        const initializer = addZrustRustc(b, b.fmt("refuse {s} under ZRUST_BACKEND=zjit", .{name}), b.path("tests/zjit-refusals/initializer_data.rs"), flags);
        initializer.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
        if (pointer) initializer.addArgs(&.{ "--cfg", "pointer" });
        initializer.addArg("-o");
        _ = initializer.addOutputFileArg(name);
        initializer.expectStdErrMatch("among the initializers that is not an array of function pointers is not supported by zjit");
        initializer.expectExitCode(1);
        step.dependOn(&initializer.step);
    }

    // Past zjit's 64 arguments: refused by name, not as a broken ZRMIR.
    const seventy = addZrustRustc(b, "refuse a signature of 70 arguments under ZRUST_BACKEND=zjit", b.path("tests/zjit-refusals/seventy_args.rs"), flags);
    seventy.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    seventy.addArg("-o");
    _ = seventy.addOutputFileArg("seventy_args");
    seventy.expectStdErrMatch("a call or a signature with more arguments than zjit takes is not supported by zjit");
    seventy.expectExitCode(1);
    step.dependOn(&seventy.step);

    const fallback = addZrustRustc(b, "give LLVM what zjit refuses", refused, flags);
    fallback.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "1");
    fallback.addArg("-o");
    _ = fallback.addOutputFileArg("variadic_call");
    fallback.expectStdErrMatch("LLVM, zjit refused it: ");
    fallback.expectExitCode(0);
    step.dependOn(&fallback.step);

    // `ZRUST_ZJIT_VERBOSE=2` goes on past the first refusal: every one, with its function, block and statement,
    // source position and ZRMIR. The coverage script reads that and counts the reasons of the unit.
    const report = addZrustRustc(b, "report every refusal under ZRUST_ZJIT_VERBOSE=2", b.path("tests/zjit-refusals/many.rs"), &.{});
    report.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "2");
    report.addArg("-o");
    _ = report.addOutputFileArg("many");
    report.expectStdErrMatch("LLVM, zjit refused it: ");
    report.expectStdErrMatch("refused 1/");
    report.expectStdErrMatch("a C-variadic function is not supported by zjit");
    report.expectStdErrMatch("SECTIONED` in the section `");
    report.expectStdErrMatch("12two_refusals` bb0[1] at tests/zjit-refusals/many.rs:29:6: the cast `pointer_expose_address` to a 128-bit integer");
    report.expectStdErrMatch("12two_refusals` bb0[3] at tests/zjit-refusals/many.rs:29:30: the cast `pointer_expose_address` to a 128-bit integer");
    report.expectStdErrMatch("    zrmir: {\"assign\":");
    report.expectStdErrMatch("the cast `pointer_with_exposed_provenance` of a 128-bit integer is not supported by zjit");
    report.expectExitCode(0);
    const log = report.captureStdErr(.{});
    const coverage = b.addSystemCommand(&.{"python3"});
    coverage.setName("count the refusals with scripts/zjit_coverage.py");
    coverage.addFileArg(b.path("scripts/zjit_coverage.py"));
    coverage.setStdIn(.{ .lazy_path = log });
    coverage.expectStdOutMatch("zjit share: 50.0%");
    coverage.expectStdOutMatch("units by number of distinct reasons: 4: 1");
    coverage.expectStdOutMatch("the cast `pointer_expose_address` to a 128-bit integer");
    coverage.expectStdOutMatch("a C-variadic function");
    coverage.expectExitCode(0);
    step.dependOn(&coverage.step);

    // A refusal that names a type. Only AArch64 passes a SIMD vector in a register in the Rust ABI; elsewhere it goes
    // by pointer, which zjit compiles.
    if (arch == .aarch64) addNamedRefusalTests(b, step);

    // Values of 3, 5 and 6 bytes between a unit zjit compiles and one LLVM compiles, both ways.
    const mixed_name = "odd_sizes_mixed";
    const mixed = addZrustRustc(b, "pass odd-sized values between zjit and LLVM", b.path("tests/zjit-refusals/odd_sizes_mixed.rs"), &.{ "-C", "codegen-units=16" });
    mixed.setEnvironmentVariable("ZRUST_ZJIT_VERBOSE", "2");
    mixed.addArg("-o");
    const mixed_exe = mixed.addOutputFileArg(mixed_name);
    mixed.expectExitCode(0);
    const mixed_log = mixed.captureStdErr(.{});
    // `llvm_side` is refused for its cast and nothing else; `zjit_side` is not refused at all.
    const units = std.Build.Step.Run.create(b, "check that zjit compiles zjit_side and LLVM llvm_side");
    units.addArgs(&.{
        "sh", "-c",
        \\grep -q 'llvm_side.*the cast `pointer_with_exposed_provenance` of a 128-bit integer' "$1" && ! grep -q 'zjit_side' "$1"
        ,
        "sh",
    });
    units.addFileArg(mixed_log);
    units.expectExitCode(0);
    step.dependOn(&units.step);
    const mixed_run = std.Build.Step.Run.create(b, "run odd_sizes_mixed");
    mixed_run.addFileArg(mixed_exe);
    mixed_run.expectStdOutEqual("[2, 3, 1] [1, 2, 3, 4, 5, 6]\n");
    step.dependOn(&mixed_run.step);

    const optimized = addZrustRustc(b, "refuse -O under ZRUST_BACKEND=zjit", b.path("tests/run-pass/exit42.rs"), &.{ "-O", "-C", "panic=abort" });
    optimized.setEnvironmentVariable("ZRUST_BACKEND", "zjit");
    optimized.addArg("-o");
    _ = optimized.addOutputFileArg("exit42");
    optimized.expectStdErrMatch("zjit writes only unoptimized object files");
    optimized.expectExitCode(1);
    step.dependOn(&optimized.step);

    const unknown = addZrustRustc(b, "refuse an unknown ZRUST_BACKEND", b.path("tests/run-pass/exit42.rs"), &.{ "-C", "panic=abort" });
    unknown.setEnvironmentVariable("ZRUST_BACKEND", "cranelift");
    unknown.addArg("-o");
    _ = unknown.addOutputFileArg("exit42");
    unknown.expectStdErrMatch("ZRUST_BACKEND is `cranelift`, and is one of auto, llvm, zjit and zjit-debug");
    unknown.expectExitCode(1);
    step.dependOn(&unknown.step);

    addDebugBackendTests(b, step);
}

/// `ZRUST_BACKEND=zjit-debug`: strict debug and LLVM release independent of debug assertions.
fn addDebugBackendTests(b: *std.Build, all: *std.Build.Step) void {
    const step = b.step("test-debug-backend", "Make debug crates zjit's alone and leave release crates to LLVM under ZRUST_BACKEND=zjit-debug");
    all.dependOn(step);
    const variadic_call = b.path("tests/zjit-refusals/variadic_call.rs");
    const profiles = b.addSystemCommand(&.{"sh"});
    profiles.addFileArg(b.path("tests/support/debug-profiles.sh"));
    profiles.addFileArg(b.graph.path(.install_bin, "zrust"));
    profiles.addFileArg(variadic_call);
    profiles.step.dependOn(b.getInstallStep());
    profiles.has_side_effects = true;
    profiles.expectStdOutMatch("profile matrix ok");
    profiles.expectExitCode(0);
    step.dependOn(&profiles.step);
    if (@import("builtin").os.tag == .macos and @import("builtin").cpu.arch == .aarch64) {
        const shared = b.addSystemCommand(&.{"sh"});
        shared.addFileArg(b.path("tests/support/shared-libtest.sh"));
        shared.addFileArg(b.graph.path(.install_bin, "zrust"));
        shared.addFileArg(b.path("scripts/prepare-libtest.sh"));
        shared.step.dependOn(b.getInstallStep());
        shared.has_side_effects = true;
        shared.expectStdOutMatch("shared libtest ok");
        shared.expectExitCode(0);
        step.dependOn(&shared.step);
    }
    const debug = addZrustRustc(b, "refuse a debug unit zjit cannot compile under ZRUST_BACKEND=zjit-debug", variadic_call, &.{"--edition=2024"});
    debug.setEnvironmentVariable("ZRUST_BACKEND", "zjit-debug");
    debug.setEnvironmentVariable("ZRUST_BACKEND_AUDIT", "1");
    debug.addArg("-o");
    _ = debug.addOutputFileArg("variadic_call");
    debug.expectStdErrMatch("could not compile the crate `variadic_call`");
    debug.expectStdErrMatch("-cgu.0.rcgu.zrmir: `_RNvC");
    debug.expectStdErrMatch("a C-variadic function is not supported by zjit");
    debug.expectStdErrMatch("llvm_load=0 llvm_compile=0");
    debug.expectExitCode(1);
    step.dependOn(&debug.step);

    const release = addZrustRustc(b, "leave a release crate to LLVM under ZRUST_BACKEND=zjit-debug", variadic_call, &.{ "--edition=2024", "-O" });
    release.setEnvironmentVariable("ZRUST_BACKEND", "zjit-debug");
    release.setEnvironmentVariable("ZRUST_BACKEND_AUDIT", "1");
    release.addArg("-o");
    const release_exe = release.addOutputFileArg("variadic_call");
    release.expectStdErrMatch("native=0 cache=0 llvm_load=1 llvm_compile=2");
    release.expectExitCode(0);
    const release_run = std.Build.Step.Run.create(b, "run variadic_call built for release under ZRUST_BACKEND=zjit-debug");
    release_run.addFileArg(release_exe);
    release_run.expectStdOutEqual("-2\n");
    step.dependOn(&release_run.step);

    const optimized = addZrustRustc(b, "keep an optimized standalone crate on LLVM under ZRUST_BACKEND=zjit-debug", b.path("tests/run-pass/hello.rs"), &.{ "--edition=2024", "-O", "-C", "debug-assertions" });
    optimized.setEnvironmentVariable("ZRUST_BACKEND", "zjit-debug");
    optimized.setEnvironmentVariable("ZRUST_BACKEND_AUDIT", "1");
    optimized.addArg("-o");
    const optimized_exe = optimized.addOutputFileArg("hello");
    optimized.expectStdErrMatch("native=0 cache=0 llvm_load=1 llvm_compile=2");
    optimized.expectExitCode(0);
    const optimized_run = std.Build.Step.Run.create(b, "run hello built optimized with debug assertions under ZRUST_BACKEND=zjit-debug");
    optimized_run.addFileArg(optimized_exe);
    optimized_run.expectStdOutEqual("hello\n");
    step.dependOn(&optimized_run.step);

    // The release path keeps what it does with LTO: ZRust runs none, and says so as it does under `auto`.
    const lto = addZrustRustc(b, "refuse -C lto=fat under ZRUST_BACKEND=zjit-debug as under auto", b.path("tests/run-pass/exit42.rs"), &.{ "-O", "-C", "lto=fat", "-C", "panic=abort" });
    lto.setEnvironmentVariable("ZRUST_BACKEND", "zjit-debug");
    lto.addArg("-o");
    _ = lto.addOutputFileArg("exit42");
    lto.expectStdErrMatch("zrust: `-C lto=fat` is not supported");
    lto.expectExitCode(1);
    step.dependOn(&lto.step);
}

fn addRun(
    b: *std.Build,
    name: []const u8,
    exe: std.Build.LazyPath,
    program: *const Program,
    end: std.process.Child.Term,
) *std.Build.Step {
    const run = std.Build.Step.Run.create(b, name);
    run.addFileArg(exe);
    run.expectStdOutEqual(program.stdout);
    run.addCheck(.{ .expect_term = end });
    // The runtime says on the standard error why it aborts a program, which would show up as noise in the test output.
    if (program.panics) _ = run.captureStdErr(.{});
    return &run.step;
}

/// The shim cannot generate code on its own, and says where to get it rather than failing somewhere less obvious.
fn addDriverlessTest(b: *std.Build, shim: Shim) *std.Build.Step {
    const rustc = addShimRustc(b, shim);
    rustc.setName("refuse to build without the driver");
    rustc.removeEnvironmentVariable("ZRUST_CODEGEN");

    rustc.expectStdErrMatch("error: zrust: ZRUST_CODEGEN is not set; run rustc through the `zrust` driver");
    rustc.expectExitCode(1);
    return &rustc.step;
}

/// A module the code generator fails on fails the build that produced it, dump or not.
fn addFailingCodegenTest(b: *std.Build, shim: Shim, zrmir_only: bool) *std.Build.Step {
    const rustc = addShimRustc(b, shim);
    // Stands in for a `zrust-codegen` that finds a fault: it exits with a failure whatever it is given.
    rustc.setEnvironmentVariable("ZRUST_CODEGEN", "false");
    if (zrmir_only) {
        rustc.setName("fail the dump when the ZRMIR is rejected");
        rustc.setEnvironmentVariable("ZRUST_ZRMIR_ONLY", "1");
        rustc.expectStdErrMatch("error: zrust: false rejected the ZRMIR");
    } else {
        rustc.setName("fail the build when a module is not compiled");
        rustc.removeEnvironmentVariable("ZRUST_ZRMIR_ONLY");
        rustc.expectStdErrMatch("error: zrust: false could not compile the crate `");
    }
    rustc.expectExitCode(1);
    return &rustc.step;
}

/// Overrides the number of threads the shim gives `zrust-codegen`, which is otherwise what the jobserver allows.
const threads_env = "ZRUST_CODEGEN_THREADS";

const CodegenThreads = struct {
    name: []const u8,
    rustc_args: []const []const u8 = &.{},
    /// The value of `ZRUST_CODEGEN_THREADS`, or null to leave it unset.
    threads: ?[]const u8 = null,
    /// What the standard error must say.
    expect: []const u8,
};

/// The number of threads the shim passes to the code generator, seen by a stand-in that only repeats its arguments.
fn addCodegenThreadsTest(b: *std.Build, shim: Shim, case: CodegenThreads) *std.Build.Step {
    const rustc = addShimRustc(b, shim);
    rustc.setName(case.name);
    rustc.addArgs(case.rustc_args);
    rustc.setEnvironmentVariable("ZRUST_CODEGEN", b.root.joinString(b.allocator, "tests/support/codegen-args.sh") catch @panic("OOM"));
    rustc.removeEnvironmentVariable("ZRUST_ZRMIR_ONLY");
    // A kept dump goes to files, not through `--stdin`, which the expectations name.
    rustc.removeEnvironmentVariable("ZRUST_KEEP_ZRMIR");
    if (case.threads) |threads| rustc.setEnvironmentVariable(threads_env, threads) else rustc.removeEnvironmentVariable(threads_env);
    rustc.expectStdErrMatch(case.expect);
    rustc.expectExitCode(1);
    return &rustc.step;
}

/// A build's stream has no name of a type in it, not even the placeholder that stood for one before the code generator
/// wrote it itself. Seen by a stand-in that reads the stream and counts.
fn addNamelessStreamTest(b: *std.Build, shim: Shim) *std.Build.Step {
    const rustc = addShimRustc(b, shim);
    rustc.setName("send the code generator no placeholder for a type name");
    rustc.setEnvironmentVariable("ZRUST_CODEGEN", b.root.joinString(b.allocator, "tests/support/codegen-stream.sh") catch @panic("OOM"));
    // Either would have the shim write files with every name in them, and no stream.
    rustc.removeEnvironmentVariable("ZRUST_ZRMIR_ONLY");
    rustc.removeEnvironmentVariable("ZRUST_KEEP_ZRMIR");
    rustc.expectStdErrMatch(" modules with 0 placeholders for a type name");
    rustc.expectExitCode(1);
    return &rustc.step;
}

/// `--threads` takes a count of at least one; no thread at all would compile nothing.
fn addThreadCountTest(b: *std.Build, codegen: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName("refuse --threads 0");
    run.addArgs(&.{ "--threads", "0", "--in", "1.zrmir", "--out", "1.o" });
    run.expectStdErrMatch("zrust-codegen: --threads takes a count of at least 1, not `0`");
    run.expectExitCode(2);
    return &run.step;
}

/// A crate is fixed in one round only if the code generator names every module it could not compile, not the first.
fn addEveryFailureTest(b: *std.Build, codegen: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName("report every module that is not compiled");
    run.addArgs(&.{ "--in", "missing-1.zrmir", "missing-2.zrmir", "--out", "1.o", "2.o" });
    run.expectStdErrMatch("zrust-codegen: cannot read missing-1.zrmir: FileNotFound");
    run.expectStdErrMatch("zrust-codegen: cannot read missing-2.zrmir: FileNotFound");
    run.expectExitCode(1);
    return &run.step;
}

/// Under `--stdin-indexed` each module names its place in `--in`; one that names no place, or one already sent, or a
/// stream that ends inside an index, is refused rather than compiled into the wrong output.
fn addIndexedStreamTest(b: *std.Build, codegen: *std.Build.Step.Compile, name: []const u8, stdin: []const u8, expect: []const u8) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName(name);
    run.addArgs(&.{ "--stdin-indexed", "--in", "1.zrmir", "2.zrmir", "--out", "1.o", "2.o" });
    run.setStdIn(.{ .bytes = stdin });
    run.expectStdErrMatch(expect);
    run.expectExitCode(1);
    return &run.step;
}

/// A stream that ends early leaves some modules without input. Those that did arrive are still compiled and still
/// reported: here the first, one byte that is no module, whose own error used to be lost.
fn addCutStreamTest(b: *std.Build, codegen: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName("report the modules that arrived before a stream was cut");
    run.addArgs(&.{ "--stdin-indexed", "--in", "1.zrmir", "2.zrmir", "--out", "1.o", "2.o" });
    run.setStdIn(.{ .bytes = "\x00\x00\x00\x00" ++ "\x01\x00\x00\x00\x00\x00\x00\x00" ++ "x" });
    run.expectStdErrMatch("zrust-codegen: the standard input ends before module 2 of 2");
    run.expectStdErrMatch("1.zrmir");
    run.expectExitCode(1);
    return &run.step;
}

/// Modules and outputs are paired by position, so a count that does not match is refused before anything is written.
fn addUnpairedOutputTest(b: *std.Build, codegen: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(codegen);
    run.setName("refuse modules without an output each");
    run.addArgs(&.{ "--in", "1.zrmir", "2.zrmir", "--out", "1.o" });
    run.expectStdErrMatch("zrust-codegen: compiling takes one --out file for each --in module");
    run.expectExitCode(2);
    return &run.step;
}

/// rustc on `tests/run-pass/hello.rs` with the shim as its backend, bypassing the driver.
fn addShimRustc(b: *std.Build, shim: Shim) *std.Build.Step.Run {
    const rustc = addRustCommand(b, &.{"rustc"});
    rustc.setCwd(b.path("."));
    rustc.addPrefixedFileArg("-Zcodegen-backend=", shim.path);
    rustc.addFileArg(b.path("tests/run-pass/hello.rs"));
    rustc.addArg("--out-dir");
    _ = rustc.addOutputDirectoryArg("hello");
    rustc.step.dependOn(shim.build);
    return rustc;
}

/// A command of the pinned Rust toolchain. Its working directory must be inside the repository:
/// rustup picks the nightly from rust-toolchain.toml by walking up from there.
fn addRustCommand(b: *std.Build, argv: []const []const u8) *std.Build.Step.Run {
    const run = b.addSystemCommand(argv);
    // An inherited RUSTUP_TOOLCHAIN (mise exports one for a globally configured rust) outranks rust-toolchain.toml.
    run.removeEnvironmentVariable("RUSTUP_TOOLCHAIN");
    // Neither cargo's nor rustc's real inputs (the shim sources, the sysroot) are visible to the build
    // graph; a cached Run step would hide changes to them.
    run.has_side_effects = true;
    return run;
}
