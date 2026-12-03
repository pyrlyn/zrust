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
