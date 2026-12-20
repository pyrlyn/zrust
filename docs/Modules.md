---
title: Modules
tags:
  - zrust
  - module
---

# Modules

One section per build target or source area. [Architecture](Architecture.md) shows how they fit together, and
`build.zig` is where each target is declared.

## Driver: `zrust` and `zrust-rustc`

Root: `src/main.zig`. Installed twice, as `zig-out/bin/zrust` and as `zig-out/bin/zrust-rustc` (the same program,
which behaves as `zrust rustc` when started under that name).

| File | What it holds |
| --- | --- |
| `src/main.zig` | The commands (`rustc`, `build`, `dump-zrmir`, `cargo`, `--version`, `--help`) and `runRustc`, which starts the pinned rustc with the shim as its backend. |
| `src/rustc_args.zig` | rustc's command line as far as the driver reads it. |
| `src/incremental.zig` | Whether a crate is compiled with `-C incremental` (`ZRUST_INCREMENTAL`: `auto`, `always`, `never`). |
| `src/executable_exports.zig` | The rule that links an executable without exported symbols on Apple targets. |
| `src/cargo.zig` | `zrust cargo`: environment and arguments for Cargo, Apple Silicon only. |
| `src/cargo_set.zig` | Prepared sets of compiled Cargo units ([CARGO_SETS](CARGO_SETS.md)). |

Depends on: the Zig standard library and the build options `build.zig` passes in (version, pinned toolchain, path
of its rustc). It does not link LLVM or zjit.

## Experimental MIR runner

The [Apple Silicon runner](MIR_RUN.md) is built only by `mise run build-mir`. Its entry point is
`src/mir_main.zig`. The shim exports one local binary unit or the selected call graph of a Cargo library.
`src/mir/program.zig` validates the entry and prepares the bodies, `src/mir/vm.zig` executes a program or a Unicode sweep
and `src/mir/promote.zig` compiles one leaf in memory. For [explicit native imports](MIR_RUN.md#native-dependencies),
`src/mir/imports.zig` matches compiler records to Cargo artifacts. `src/mir/native.zig` builds, verifies and loads
the C entry points in `shim/src/mir_adapter.rs` and keeps the library alive during dispatch.
For [cross-process reuse](MIR_RUN.md#reusing-a-native-adapter), `src/mir/adapter_key.zig` identifies the installed
tools and `src/mir/adapter_store.zig` reads and atomically publishes the verified object and image.
[Checked MIR reuse](MIR_RUN.md#reusing-checked-mir) uses the same store with a separate format.
`src/mir/checked.zig` handles the Cargo workspace wrapper and publication.
`src/mir/inputs.zig` checks command arguments, dependency artifacts, rustc checksums and environment inputs.
For [repeat launches without Cargo](MIR_RUN.md#repeating-a-launch-without-cargo), `src/mir/warm.zig` checks a private
index against those inputs and both caches. `src/mir/project.zig` verifies workspace discovery, Cargo configuration,
dependency sources and the supported build scripts.
For [source edits](MIR_RUN.md#rechecking-edits-without-cargo), `src/mir/recheck.zig` validates the recorded command,
runs the pinned compiler in private output storage and checks the new dep-info against the expected inputs.
For [resident analysis](MIR_RUN.md#resident-incremental-analysis), `src/mir/resident.zig` controls the lifetime and pipes of
`shim/src/bin/zrust-mir-rustc.rs` and retains one prior export for exact reversions. The shim calls the pinned
rustc driver against the primed graph for each analysis. [The worker's leaf check](../shim/src/leaf.rs)
compares the new HIR, enclosing source and item edges with the initial compilation before reusing
placement for the selected graph. Every distinct edit still goes through rustc analysis and the MIR encoder. [Project input checks](../src/mir/fence.zig) watch
the overlapping graph walk and confirm path identities before publication. `src/mir/digests.zig`
keeps session-local digests of settled tools and Cargo artifacts.
For [native dependency edits](MIR_RUN.md#rechecking-a-dependency-without-cargo), `src/mir/dependency.zig` pairs a rebuilt parser archive with its metadata, supplies those bytes to the caller and binds the private generation to both caches.
For [transitive edits](MIR_RUN.md#rechecking-a-transitive-dependency-without-cargo), `src/mir/search.zig` creates private library search paths for compiler checks and adapter linking. Both paths use the verified replacement archive and metadata.

For [shared edits](MIR_RUN.md#rechecking-a-shared-dependency-without-cargo), the [project check](../src/mir/project.zig) identifies all independent consumers. The [runner](../src/mir/warm.zig) rebuilds them before the parser and checks the complete generation on subsequent launches.

## Shim: `libzrust_shim`

Root: `shim/src/lib.rs`, crate `zrust_shim` (`shim/Cargo.toml`, a `dylib` with no `[dependencies]`). Built by
`cargo build --release --locked` from `build.zig` and copied to `zig-out/lib/`. It is the only Rust code of the
project and uses rustc's own crates through `rustc_private` ([toolchain.md](../toolchain.md), "Rust sysroot").

| File | What it holds |
| --- | --- |
| `shim/src/backend.rs` | The `CodegenBackend` implementation: `codegen_crate`, `join_codegen`, `link`; starts `zrust-codegen`; reuse of incremental work products. |
| `shim/src/encode.rs` | Translates the mono items of one codegen unit into a ZRMIR module. |
| `shim/src/zrmir.rs` | The ZRMIR data model, writing side. |
| `shim/src/binary.rs` | The binary form of ZRMIR that a build streams. |
| `shim/src/deferred_names.rs` | Type names printed only when a report of the code generator needs one. |
| `shim/src/collect_ahead.rs` | Runs the item collector's queries on all threads ahead of the collector. |
| `shim/src/early_metadata.rs` | Lets the metadata of a debug library be written before its functions are collected. |
| `shim/src/stale_objects.rs` | Removes object files that earlier compilations of a crate left in its output directory. |

## ZRMIR: `src/zrmir.zig` and `src/zrmir/`

The reading side of the format; [ZRMIR](ZRMIR.md) is its specification. No LLVM: `mise run test-zrmir` runs its
tests alone.

| File | What it holds |
| --- | --- |
| `src/zrmir/schema.zig` | The data model; the declarations are the wire format. |
| `src/zrmir/codec.zig` | Reading and writing modules as JSON. |
| `src/zrmir/binary.zig` | Reading and writing the binary form. |
| `src/zrmir/validate.zig` | Checks the shape cannot express: ids that point into their tables, invariants the code generator relies on. |
| `src/zrmir/Diagnostic.zig` | Why a module was rejected. |

## Code generator: `zrust-codegen`

Root: `src/codegen_main.zig` (command line, threads, `--stdin` and `--stdin-indexed` streams, object cache). Depends on the `pyrlyn_jit`
module of the zjit package and on libc; it does not link LLVM itself.

| File | What it holds |
| --- | --- |
| `src/codegen.zig` | What the program and its LLVM half share. |
| `src/codegen/compile.zig` | Which code generator a decoded module goes to, and zjit's turn at it. |
| `src/codegen/zjit.zig`, `src/codegen/zjit/body.zig` | The lowering of a ZRMIR module to zjit, and the object it writes ([ZJIT](ZJIT.md)). |
| `src/codegen/atomics.zig`, `atomics_a64.zig`, `atomics_native.zig`, `atomic_symbols_macho.zig` | Atomic helper functions for what zjit compiles, and their native writer on Apple AArch64. |
| `src/codegen/native_barrier.zig`, `macho_symbols.zig`, `macho_dylib.zig`, `array_subslice.zig` | Narrow helpers: the AArch64 ISB barrier, Mach-O symbol tables and load commands, fixed-array subslices. |
| `src/codegen/llvm_library.zig`, `llvm_abi.zig` | Loading the LLVM half on demand, and the interface between the two halves. |
| `src/codegen/backend_audit.zig` | The opt-in `ZRUST_BACKEND_AUDIT` summary of native and LLVM work. |
| `src/object_cache.zig` | The content-addressed cache of object files ([ZRMIR](ZRMIR.md), §8.1). |

## LLVM half: `libzrust_codegen_llvm`

Root: `src/codegen_llvm.zig`, a dynamic library linked against `libLLVM-22` with an rpath to its directory. The
LLVM-C bindings are generated by `b.addTranslateC` from `src/llvm/c.h` and imported as `llvm_c`.

| File | What it holds |
| --- | --- |
| `src/codegen/module.zig` | Lowers a ZRMIR module to an LLVM module. |
| `src/codegen/function.zig` | Lowers one MIR body into its LLVM function. |
| `src/codegen/types.zig`, `abi.zig`, `enums.zig` | Layouts as LLVM types, function ABIs as signatures, enum tags. |
| `src/codegen/rvalue.zig`, `consts.zig`, `globals.zig` | Scalar operators and casts, constants, statics and anonymous memory. |
| `src/codegen/intrinsics.zig`, `simd.zig`, `shims.zig` | Intrinsics, `simd_*` intrinsics, and the functions rustc asks a code generator to make up. |
| `src/codegen/attributes.zig`, `debuginfo.zig` | Function and static attributes; DWARF line tables. |
| `src/codegen/target.zig`, `emit.zig` | The target machine; verify, optimize, write out. |
| `src/codegen/atomics_llvm.zig` | The LLVM writer of the atomic helpers object. |

## JIT runner: `zrust-jit` and `zrust-jit-ld`

Root: `src/jit_main.zig`, installed under both names; `zig build jit` builds only these. Depends on the zjit package
and libc, not on LLVM. Used on Apple Silicon ([ZJIT](ZJIT.md#jit-mode-opt-in)).

| File | What it holds |
| --- | --- |
| `src/jit/link.zig` | Links Mach-O arm64 objects and archive members into one image in memory and finds `main`. |
| `src/jit/macho.zig` | Reads Mach-O relocatable objects and `ar` archives. |
| `src/jit/tls.zig` | Thread-local storage of the linked image. |
| `src/jit/unwind.zig` | Unwind info of the linked image. |
| `src/jit/debug.zig`, `gdb_jit.zig` | The GDB JIT interface, so a debugger sees the code. |

## Frontend cache: `src/frontend_cache.zig`

Fingerprints and a dependency graph for the planned frontend cache: step 1 of
[FRONTEND_CACHE](FRONTEND_CACHE.md). Nothing in it touches the disk or runs rustc. The later steps of that design
are not built; today the driver uses its hashing (`Hasher`, `contentsHash`, `Fingerprint`) in `src/cargo.zig` and
`src/cargo_set.zig`.

## Scripts: `scripts/`

Python (standard library only) and shell, run through `mise run` tasks ([Build](Build.md)).

| Scripts | Purpose |
| --- | --- |
| `difftest.py` | Differential tests on generated programs ([DIFFTEST](DIFFTEST.md)). |
| `rust_ui_subset.py`, `rust_upstream_suite.py`, `rust_upstream_manifest.json` | rustc's own tests run through ZRust ([UPSTREAM_TESTS](UPSTREAM_TESTS.md)). |
| `bench_tokio.py`, `bench_tokio_incremental.py`, `single_harness.py`, `tokio.lock` | The tokio benchmarks ([BENCH_TOKIO](BENCH_TOKIO.md)). |
| `zbmk_bench.py`, `zbmk_invoke.py`, `zbmk_tokio_once.py` | The same comparison through zbmk ([ZBMK](benchmarks/ZBMK.md)); suites in `suites/`. |
| `bench_cargo.py`, `cargo_external.py`, `cargo_fixture.py`, `bench_lsp.py`, `bench_cold.py`, `bench_growth.py`, `bench_runner_ab.py` | Cargo, editor and growth measurements behind the reports in `docs/perf/`. |
| `zjit_coverage.py`, `backend_audit.py`, `bench_backend_audit.py` | Summaries of `ZRUST_ZJIT_VERBOSE` and `ZRUST_BACKEND_AUDIT` output. |
| `target_size.py` | What a Cargo target directory is made of. |
| `prepare-libtest.sh`, `ci-windows.sh` | A shared libtest for strict dev tests; the Windows CI subset. |
| `test_*.py` | Unit tests of the scripts above. |

## Tests: `tests/`

| Path | Purpose |
| --- | --- |
| `tests/run-pass/` | Programs with their expectations in header comments; built by ZRust and by stock rustc. |
| `tests/zjit-refusals/` | Programs zjit must refuse with a named reason. |
| `tests/multi-crate/` | A library and a program built with the code generators mixed. |
| `tests/jit/` | JIT mode programs. |
| `tests/support/` | Shell and Python checks, C and Rust fixtures, and `docs.py`, the documentation check. |
| `tests/ui-subset.txt` | The list of rustc UI tests that `mise run ui-subset` runs. |
