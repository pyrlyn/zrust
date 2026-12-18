---
title: "A smaller target directory"
tags:
  - zrust
  - guide
---

# A smaller target directory

Most of a `target` directory is not decided by ZRust's code: it follows from settings of Cargo and rustc, and from how
the library under test is linked into its tests. This page lists the settings that make the directory smaller, what
each saves and what each costs. The figures are the tokio test build (194 test executables) on macOS, measured in
[`perf/2026-12-small-target.md`](perf/2026-12-small-target.md).

| Build | After a clean build, MB | After rebuilds of all tests, MB |
| --- | ---: | ---: |
| ZRust as it is | 1,088 | 1,406 |
| With the three settings of the environment | 793 | 1,104 |
| And the library under test as a shared library | 531 | 820 |

Rebuild times after an edit stay the same under the first three settings. The fourth adds 0.1 s to a rebuild of the
library, and 0.3 to 0.5 s to a rebuild of the library and one test.

## The settings

```sh
RUSTC=<zrust>/zig-out/bin/zrust-rustc \
RUSTFLAGS="-Zunstable-options -Csymbol-mangling-version=legacy -Cprefer-dynamic" \
cargo +nightly-2026-11-24 test
```

and, in the manifest of the library under test:

```toml
[lib]
crate-type = ["dylib"]
```

| Setting | Saves, MB | What it does | What it costs |
| --- | ---: | --- | --- |
| The Cargo of the nightly toolchain | 59 | An `.rlib` no longer holds a copy of the metadata that is in the `.rmeta` beside it | A Cargo newer than the stable one |
| `-C symbol-mangling-version=legacy` | 132 | A symbol's name is its path and a hash, without its generic arguments | Needs `-Zunstable-options`. A backtrace shows `FnOnce::call_once` where it showed `<fn() as FnOnce<()>>::call_once`. lldb shows the hash and escapes: `app::outer::hdf1a7d7bcac76ee1` |
| `-C prefer-dynamic` | 104 | Executables use the toolchain's shared standard library and do not each hold a copy | An executable started by hand needs the toolchain's library directory in the dynamic linker's search path; `cargo test` and `cargo run` set it |
| The library under test as a `dylib` | 262 | The tests share one copy of the library | A line in the library's manifest, and it needs `-C prefer-dynamic`. A rebuild of the library and one test takes 0.3 to 0.5 s more. A test executable names the library by its path in the target directory |

The savings are for the tokio build, each setting added to the ones above it. What the last one saves grows with
the number of test executables and the size of the library.

## What ZRust does on its own

- It compiles only large crates with rustc's incremental data, which is what rebuilds add to the directory (288 MB
  for tokio's nine large crates). `ZRUST_INCREMENTAL=never` writes none, and a rebuild of the tokio library then
  takes 2.0 s instead of 1.2 s ([`perf/2026-12-incremental-choice.md`](perf/2026-12-incremental-choice.md), measured
  without the settings of this page).
- On macOS it links executables without exported symbols
  ([`perf/2026-12-executable-exports.md`](perf/2026-12-executable-exports.md)).
- After it has linked a crate it removes the object files the crate's earlier compilations left in the directory:
  118 MB after rebuilds of all of tokio's tests with the stable Cargo. The nightly Cargo removes them itself
  ([`perf/2026-12-stale-objects.md`](perf/2026-12-stale-objects.md)).

## Settings that do not pay

- `-C link-arg=-Wl,-x` (no local symbols in linked files) saves 31 MB without the shared library and 16 MB with it.
  A backtrace then has names only as long as the object files of the build are where the build left them: without
  them most frames are `<unknown>`.
- `codegen-units = 16` makes the directory 9 MB larger and adds two thirds to the processor time of a rebuild of the
  library. ZRust already compiles the small crates without incremental data, in sixteen units; the setting only
  makes the units of the large crates coarser, so that an edit recompiles more.
- `strip` and `debug = 0` give up debugging and the names in a backtrace.

## What is left

With all four settings the 531 MB are executables (211 MB), object files (200 MB), `.rmeta` (51 MB), `.rlib` (35 MB)
and shared libraries (33 MB). The object files hold the debug information; on macOS a debugger and a backtrace
read it from them.

## Sharing libtest in strict debug

On Apple Silicon the pinned distribution ships the test runtime as an archive.
Linking the same runner into 190 programs costs space even with dynamic std.
The opt-in driver flag below makes rustc resolve one additional dylib for Cargo
dev tests. Each harness keeps its own process, entry point, test list and
filtering. The runtime comes from the same nightly as the tests.
The preparation step creates a **new** target directory. Keep its location
fixed, including the dylib and its debug objects. Use a fresh directory for
another toolchain. The path is part of Cargo's RUSTFLAGS fingerprint.

Run from the ZRust checkout with the pinned nightly active. Use an absolute
target path without spaces for the RUSTFLAGS example. For the T24 numbers
the scratch Tokio manifest also contains the dylib setting above.

```sh
mise run build
export RUSTC="$PWD/zig-out/bin/zrust-rustc" ZRUST_BACKEND=zjit-debug
export CARGO_TARGET_DIR="/absolute/path/to/new-target" CARGO_INCREMENTAL=1
mise run prepare-libtest -- "$CARGO_TARGET_DIR"
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic -Csymbol-mangling-version=legacy --zrust-test-dylib=$CARGO_TARGET_DIR/libzrust_test.dylib"
cargo +nightly-2026-11-24 test --manifest-path "$TOKIO/Cargo.toml" --locked --offline -p tokio --features full --lib --tests
mise run target-size -- kinds "$CARGO_TARGET_DIR"
```

Only Cargo `--test` invocations classified as strict dev receive the forced
dependency. The driver consumes the flag on probes, normal libraries and
release builds without adding the dependency. Use the ordinary environment
and original target for release and for rollback. Missing or incompatible
libraries are errors at link/build time. Keep the shared library available
at run time. Custom harnesses, cross compilation and other platforms were
outside this experiment.

## Native test launchers on Apple Silicon

Use a fresh target and the pinned nightly. Set `ZRUST_BACKEND=zjit-debug`
and pass `--zrust-compact-tests` in Cargo's RUSTFLAGS. This flag selects the
JIT linker for test harnesses only. It works independently of the shared
libtest experiment above. Choose one layout per target. Keep the Tokio
dylib setting for a comparison to T24.

```sh
mise install
mise run build
export RUSTC="$PWD/zig-out/bin/zrust-rustc"
export ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1 CARGO_INCREMENTAL=1
export CARGO_TARGET_DIR="/absolute/path/to/new-target"
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic -Csymbol-mangling-version=legacy --zrust-compact-tests"
cargo +nightly-2026-11-24 test --manifest-path "$TOKIO/Cargo.toml" --locked --offline -j4 -p tokio --features full --lib --tests --no-run
mise run target-size -- kinds "$CARGO_TARGET_DIR"
RUST_TEST_THREADS=1 cargo +nightly-2026-11-24 test --manifest-path "$TOKIO/Cargo.toml" --locked --offline -j4 -p tokio --features full --lib --tests
```

Each test retains its own executable launcher and process. The native runner
reads the existing objects and archives. It loads the pinned dynamic std
before dylibs that import std via @rpath. Pure Rust libraries keep their
object files with DWARF in the rlib. Passing `-Csplit-debuginfo=off` to those
libraries avoids loose copies alongside the archive. The debug level and
the incremental policy are unchanged. Build scripts and proc macros still
use their normal linker. Cargo release and bench ignore the compact flag.

For LLDB, set LAUNCHER to the test program reported by Cargo. Run the
following from the package's working directory with ZRUST_BIN set to the
absolute path of the installation's bin directory.

```sh
xcrun lldb -b -o 'settings set plugin.jit-loader.gdb.enable on' \
  -o 'breakpoint set -f sync_semaphore.rs -l 59' -o run -o bt -o next \
  -o 'breakpoint disable 1' -o continue -- "$ZRUST_BIN/zrust-jit" "$LAUNCHER" --exact add_permits_open
RUST_BACKTRACE=1 "$LAUNCHER" --exact panic_when_exceeds_maxpermits --nocapture
```

Rust's panic symbolizer cannot see anonymous JIT code. When RUST_BACKTRACE
is nonempty and different from 0, the launcher asks Apple's system linker
to make a temporary native image from the same objects. This costs a link
and the space for that image in the test's .jit directory until exit.
It requires the macOS SDK and a writable directory. It runs no compiler.
Leave the variable unset for normal test runs. Directly invoking the runner
under LLDB bypasses the shell and uses the JIT debug interface.

This is an opt-in layout for ordinary Cargo test harnesses on macOS arm64.
The [runner limitations](ZJIT.md) apply, including current_exe behavior.
The temporary link supports the runner's object, archive, dylib and system
framework inputs. Custom linker scripts and extra linker flags are outside
this layout. The launcher needs its original installation and target paths.
For rollback, return to the previous flags and target. No session packing,
restoration, cache pruning or separate artifact store is involved.

## Checking a live budget

After a clean build and again after the edit/revert sequence, run the
read-only budget report on the complete, idle target:

```sh
mise run target-size -- budget "$CARGO_TARGET_DIR"
```

It defaults to 200,000,000 bytes; pass a final decimal byte count to use a
different limit. It reports logical bytes and allocated file blocks
separately, counting hard links once. It exits nonzero if either exceeds
the limit, if the directory is empty, or if it detects the old T24 packed
session payloads. This is a storage check, not a rebuild, debug or test
acceptance result. Run it only with no build writing to the directory.
APFS clone extents can be shared, so file-block sums are not exact
exclusive disk usage.

The live-session subtotal includes rustc's dependency graphs, query
caches and work-product indexes, without counting the referenced objects
again in the subtotal. It tells you whether changes *outside* the current
session representation could be sufficient. On the measured
[T54 compact Tokio target](perf/t54/results.md), the nine dependency graphs
alone occupied 227,227,964 logical bytes after the final revert. This
already rules out 200 MB for that layout, even if all other live files
were removed. It is not a lower bound for a different rustc
representation. The compact layout was 260.21 MB cold and 549.90 MB after
the first revert (logical medians). Do not add savings from the shared
libtest and compact layouts: they are alternatives.

If you used the old #51 packing prototype, restore with the original
`scripts/zrust_sessions.py` at [`e09e65c`](https://github.com/pyrlyn/zrust/commit/e09e65cbd488e3c21f36514baf7370c78c555bdb)
before using that target with any current ZRust, Cargo or rustc. That
prototype remains historical. Packing and cache materialization belong
to Cargo Slim and are not part of this build or budget.
