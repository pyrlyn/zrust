---
title: "The settings for a small target directory"
tags:
  - zrust
  - research
---

# The settings for a small target directory

Measurements for T22.11, behind [`../SMALL_TARGET.md`](../SMALL_TARGET.md). T22.7 measured what each setting of
Cargo and rustc takes off the target directory of the tokio test build, on a clean build of `main` at the time. This
note measures them again on the build that has T22.8, T22.9 and T22.10, each on top of the one before it, with the
rebuilds after an edit, tokio's tests, a panic backtrace and a debugger session. No code of zrust changes.

## Summary

- Four settings take the target directory from 1,088 MB to 531 MB after a clean build, and from 1,525 MB to 820 MB
  after rebuilds of all test targets: the Cargo of the nightly toolchain, legacy symbol mangling, the standard
  library as a shared library, and tokio itself as a shared library.
- The first three are environment only and cost no build time: 793 MB after a clean build, 1,104 MB after rebuilds.
- tokio as a shared library is a line in tokio's manifest. It saves the most (262 MB) and is the only one that
  costs time: 0.1 s on a rebuild of the library, 0.3 to 0.5 s on a rebuild of the library and one test.
- With all four, tokio's tests pass as without them (190 binaries, 1,606 tests), a panic backtrace names the same
  functions and lines, and lldb stops at breakpoints set by name and by line.
- Two settings of T22.7's list do not pay on this build: `-Wl,-x` and `codegen-units = 16`.
- With the stable Cargo, object files of a crate's earlier compilations stay in the target directory: 118 MB after
  rebuilds of all test targets. The nightly Cargo's build leaves none.

## Method

- tokio at `0dfdc6ac`, `dev` profile, features `full`, `CARGO_INCREMENTAL=1`, rustc 1.102.0-nightly (`20fe935d5`,
  nightly-2026-11-24), an Apple M3 Max, macOS 27.0.1, Apple `ld` 27106.1, lldb 2103.0.34.
- One build of zrust for every variant: `main` at `3493e6f` with T22.8, T22.9 and T22.10, `ZRUST_INCREMENTAL` not
  set (`auto`).
- The variants, each with everything of the one before it:

  | Variant | What it adds |
  | --- | --- |
  | baseline | Cargo 1.100.0, no flags |
  | Cargo | Cargo 1.102.0-nightly (`ae8f06eb4`), the one of the same toolchain |
  | legacy | `RUSTFLAGS="-Zunstable-options -Csymbol-mangling-version=legacy"` |
  | std | `-Cprefer-dynamic` in `RUSTFLAGS` |
  | dylib | a copy of the tokio checkout with `[lib] crate-type = ["dylib"]` in `tokio/Cargo.toml` |
  | `-x` | `-Clink-arg=-Wl,-x` in `RUSTFLAGS` |
  | 16 units | `CARGO_PROFILE_DEV_CODEGEN_UNITS=16`, `CARGO_PROFILE_TEST_CODEGEN_UNITS=16` |

- Clean build: `cargo test -p tokio --features full --lib --tests --no-run` into an empty target directory.
- Rebuilds: the body of one function of the library (`tokio/src/sync/batch_semaphore.rs`) is changed, and Cargo
  builds the library (`cargo build -p tokio --features full`), the library and one test
  (`cargo test … --test sync_mutex --no-run`), or all test targets. Each variant has its own target directory per
  scenario. The first rebuild after the first build is reported on its own.
- The variants run in an order that alternates between repeats. The figures are medians: of 3 for the clean build,
  of 5 for the rebuilds.
- Sizes are the bytes of the files in MB of 10^6 bytes, a file with several hard links counted once, by kind of file
  as in T22.7 (its `scripts/target_size.py kinds`). A size was the same in every repeat.
- Two runs. Run 1 has the chain in the order baseline, Cargo, legacy, std, `-x`, dylib, 16 units, under load
  averages between 35 and 126. Run 2 has std, dylib and dylib with `-x`, under load averages between 30 and 58.
  The machine was in use by other work throughout, so times are to be compared within a run; processor time is the
  steadier figure, and it too is higher under the heavier load. The times of the dylib row are from run 2, where
  its neighbour is std.

## Sizes

After a clean build, MB:

| Variant | Total | Executables (199) | Object files | `.rlib` | `.rmeta` | `.dylib` | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| baseline | 1,088.0 | 639.9 | 271.1 | 100.7 | 50.8 | 24.5 | 1.2 |
| Cargo | 1,028.8 | 633.0 | 270.3 | 49.7 | 50.8 | 24.0 | 1.2 |
| legacy | 897.3 | 579.4 | 200.3 | 43.3 | 50.8 | 22.4 | 1.2 |
| std | 793.2 | 475.3 | 200.3 | 43.3 | 50.8 | 22.4 | 1.2 |
| **dylib** | **531.3** | 210.9 | 200.2 | 35.1 | 50.8 | 33.1 | 1.2 |
| `-x` | 515.1 | 200.5 | 200.2 | 35.1 | 50.8 | 27.3 | 1.2 |
| 16 units | 524.0 | 202.8 | 205.6 | 36.2 | 50.8 | 27.4 | 1.2 |

There is no incremental data after a clean build: a crate's first compilation is without it (T22.9).

After rebuilds of all test targets, MB:

| Variant | Total | Executables | rustc's incremental data | Object files | `.rlib` | `.rmeta` | `.dylib` | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| baseline | 1,525.3 | 659.1 | 299.9 | 389.5 | 100.4 | 44.0 | 24.5 | 8.0 |
| Cargo | 1,353.4 | 659.0 | 299.9 | 269.4 | 49.3 | 44.0 | 24.0 | 8.0 |
| legacy | 1,208.1 | 603.9 | 287.1 | 199.7 | 43.1 | 44.0 | 22.4 | 8.0 |
| std | 1,104.1 | 499.9 | 287.0 | 199.7 | 43.1 | 44.0 | 22.4 | 8.0 |
| **dylib** | **820.2** | 212.0 | 287.8 | 199.6 | 35.1 | 44.0 | 33.7 | 8.0 |
| `-x` | 803.9 | 201.5 | 287.8 | 199.6 | 35.1 | 44.0 | 27.8 | 8.0 |
| 16 units | 810.8 | 202.8 | 287.3 | 205.1 | 36.2 | 44.0 | 27.3 | 8.0 |

Totals of the smaller builds after their rebuilds, MB:

| Variant | The library | The library and one test |
| --- | ---: | ---: |
| baseline | 155.5 | 293.7 |
| Cargo | 114.3 | 230.4 |
| legacy | 109.4 | 218.3 |
| std | 108.1 | 214.2 |
| dylib | 112.2 | 216.2 |

The shared library pays by the number of executables that would each hold a copy of it: nothing for one test,
262 MB for 194.

## Times

Run 1, seconds (wall, then processor time in brackets):

| Variant | Clean build | The library | First rebuild of it | The library and one test | All test targets |
| --- | ---: | ---: | ---: | ---: | ---: |
| baseline | 65.3 (145.4) | 1.90 (1.14) | 6.39 (4.76) | 2.26 (2.04) | 12.45 (82.1) |
| Cargo | 44.7 (144.0) | 1.79 (1.12) | 5.57 (4.64) | 2.14 (2.02) | 11.71 (81.6) |
| legacy | 42.4 (145.2) | 1.69 (1.11) | 8.65 (5.20) | 2.13 (2.01) | 11.86 (81.6) |
| std | 47.1 (144.5) | 1.72 (1.12) | 4.58 (4.56) | 2.36 (2.03) | 11.04 (80.3) |
| std and `-x` | 58.4 (144.8) | 1.77 (1.12) | 5.96 (4.69) | 2.34 (1.97) | 10.56 (79.2) |
| dylib and `-x` | 56.6 (136.6) | 1.58 (1.34) | 5.30 (5.06) | 2.33 (2.21) | 10.86 (75.6) |
| 16 units | 51.1 (142.2) | 1.62 (2.25) | 7.41 (5.38) | 2.46 (3.06) | 11.08 (78.9) |

Run 2, seconds:

| Variant | Clean build | The library | First rebuild of it | The library and one test | All test targets |
| --- | ---: | ---: | ---: | ---: | ---: |
| std | 14.05 (112.8) | 1.04 (0.91) | 2.31 (3.07) | 1.44 (1.69) | 8.32 (77.4) |
| dylib | 13.98 (108.9) | 1.16 (1.20) | 2.51 (3.28) | 1.90 (2.01) | 8.20 (73.1) |
| dylib and `-x` | 13.60 (108.2) | 1.23 (1.22) | 2.61 (3.54) | 1.76 (1.92) | 7.91 (73.1) |

- The Cargo, the mangling and the shared standard library do not change the processor time of any build
  (1.11 to 1.14 s for the library, 2.01 to 2.04 s for the library and one test).
- tokio as a shared library takes 4 s of processor time off the clean build and the rebuild of all targets, because
  194 links are smaller. It adds 0.3 s of processor time to a rebuild of the library, which now links a shared
  library, and as much to the library and one test.
- Sixteen codegen units add 0.9 s of processor time to both small rebuilds: of the library's 16 units one is reused
  after the edit, where 250 of 256 are otherwise.

## What each setting does

- **The nightly Cargo.** An `.rlib` holds its objects and no copy of the crate's metadata: 100.7 MB to 49.7 MB.
  After rebuilds the difference is larger, and that part is object files, see the next section.
- **Legacy mangling.** 131.5 MB: symbol names are shorter, in executables (633.0 to 579.4 MB), object files (270.3
  to 200.3 MB) and `.rlib` files.
- **`-C prefer-dynamic`.** 104.1 MB, all of it in executables: none holds a copy of the standard library. An
  executable names the library as `@rpath/libstd-<hash>.dylib`; `cargo test` and `cargo run` set the dynamic
  linker's search path so that it is found.
- **tokio as a `dylib`.** 261.9 MB: executables go from 475.3 to 210.9 MB, and the shared libraries grow by 10.7 MB. It
  needs `-C prefer-dynamic`. A test executable records the library by its absolute path in the target directory.
- **`-Wl,-x`.** 31.0 MB on top of std (762.2 MB, executables 449.7 MB), 16.2 MB on top of dylib.
- **Sixteen codegen units.** 8.9 MB more, not less: the units are rustc's default wherever a crate is compiled
  without incremental data, which since T22.9 is every crate but nine.

## Object files that stay behind under the stable Cargo

After the rebuilds of all targets the baseline has 2,483 object files (389.5 MB) and the nightly Cargo's build has
2,142 (269.4 MB). A second pair of builds, three rebuilds each, was kept and looked at:

- Since T22.9 a large crate is compiled without incremental data first and with it from then on. The two
  compilations name their objects differently. With Cargo 1.100.0 the 16 objects of the first compilation stay in
  the crate's output directory beside the 257 of the later ones (tokio's unit tests: 16.7 MB beside 15.8 MB;
  `rt_common`: 52.6 MB beside 52.2 MB).
- An incremental compilation gives its objects a suffix of its own, so each one leaves a full set of names. A unit
  that was reused is one file under all of them; a unit that was compiled again is a new file, and the old one stays.
- Together that is 118 MB after three rebuilds and 120 MB after six, in the output directories of the crates that
  are compiled incrementally.
- In the nightly Cargo's build each output directory holds the objects of the last compilation only: that Cargo
  removes a unit's output directory before it compiles the unit. Since T22.12 ZRust removes the objects of earlier
  compilations itself, with either Cargo ([`2026-12-stale-objects.md`](2026-12-stale-objects.md)).

## Checks

- **tokio's tests**, `cargo test -p tokio --features full --lib --tests --no-fail-fast -- --skip fifo_multiple_writes`
  into an empty target directory: 190 binaries, 1,606 passed, 0 failed, with the four settings (the dylib row) and
  with the baseline. `fifo_multiple_writes` is left out as in T22.10's note.
- **A panic backtrace.** A program of two crates, a `dylib` library that panics three calls deep and an executable
  that calls it, built with no settings, with the settings, and with `-Wl,-x` on top. All three print the same
  frames with the same files and lines. Under legacy mangling a frame loses its generic arguments:
  `core::ops::function::FnOnce::call_once` for `<fn() as core::ops::function::FnOnce<()>>::call_once`.
- **The same with the object files moved away**, as when an executable is run where it was not built: the first two
  builds still name every frame, from the symbol table, without lines. The `-Wl,-x` build prints `<unknown>` for the
  frames of the executable and the wrong function for one frame of the library.
- **lldb**, the same program: `breakpoint set -n innermost` and `breakpoint set -f main.rs -l 3` resolve, the
  program stops at both with the source line shown, and `bt` lists the frames with files and lines, with and
  without the settings. Under legacy mangling lldb prints the names as `app::outer::hdf1a7d7bcac76ee1` and
  `std::rt::lang_start::_$u7b$$u7b$closure$u7d$$u7d$::hd71c7c3007e67c45`: with the hash, and with escapes where the
  v0 names read `{closure#0}`.

## Limits

- **macOS only.** Every figure is Mach-O on an Apple target. The settings exist on Linux; what they save there was
  not measured.
- **One project.** The savings depend on the number of test executables (194 here) and on how much of the library
  each one would hold.
- **Times under load.** Wall times differ by a factor of four between the two runs for the same build. The
  comparisons that the text draws are of processor time within a run.
- **The 200 MB that the owner asked for** are not reached by settings. What is left at 531 MB is executables
  (210.9 MB), object files with the debug information (200.2 MB), metadata (`.rmeta` 50.8 MB, `.rlib` 35.1 MB) and
  shared libraries (33.1 MB); rebuilds add rustc's incremental data of the nine large crates (287.8 MB). The library
  and one test come to 214 MB.
