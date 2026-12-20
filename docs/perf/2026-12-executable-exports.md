---
title: "Executables without exported symbols"
tags:
  - zrust
  - research
---

# Executables without exported symbols

Measurements for T22.10. On macOS the linker exports every global symbol of an executable, and rustc does not ask
it for less. The driver now has executables linked with `-no_exported_symbols`.

## Summary

- The tokio test build is 199 executables (194 tests, 5 build scripts). Their exports are 45.6 MB of 685.5 MB:
  one entry per global symbol, 3,185 of them in a small test.
- With the linker's `-no_exported_symbols` the executables are 639.9 MB and the target directory after a clean
  build goes from 1,133.6 MB to 1,088.0 MB (−4.0%).
- Build times do not change: the clean build and the rebuilds after an edit are within the noise of the machine.
- Nothing else in an executable changes. The symbol table has the same number of entries, the debug information
  is the same, a panic backtrace names the same functions, and tokio's tests pass as before.

## What an executable loses

The exports are the table the dynamic linker searches when something looks a symbol up in the executable at run
time: `dlsym` on the program itself, or a plug-in that was linked against the program and is loaded into it. A
program that does neither never reads the table. Linux executables have no such table unless one is asked for.

A program that needs its exports says so with rustc's `-Zexport-executable-symbols`, and the driver then leaves the
command line alone: rustc gives the linker the list of the symbols the program exports by name (`#[no_mangle]`), as
it does on every platform.

The rule is in `src/executable_exports.zig`. It applies only where the command line shows all of it:

- the target is an Apple one (`--target`, or the host without it);
- the compilation makes an executable and nothing else: `--test`, or `--crate-type bin` and no other crate type;
- the linker is the target's default (no `-C linker`, no `-C linker-flavor`): the option is in its spelling;
- no linker argument on the command line is about exports, and none of the command line is in a response file.

## Method

- tokio at `0dfdc6ac`, `dev` profile, features `full`, Cargo 1.100.0, rustc nightly-2026-11-24, an Apple M3 Max in
  use by other work (load averages between 8 and 74): wall times are to be compared within a table, and CPU time is
  the steadier figure.
- "Before" is zrust with T22.8 and T22.9; "after" adds this change. Both run the same code generator, so the
  object files are the same and only the link differs.
- Clean build: `cargo test -p tokio --features full --lib --tests --no-run` into an empty target directory, median
  of 3, the builds alternating.
- Rebuilds: the body of one function of the library is changed and Cargo builds the library, or the library and
  one test (`sync_mutex`); median of 9, alternating.
- Sizes are the sums of file sizes by kind, in MB of 10^6 bytes.

## Results

Target directory after a clean build, MB:

| | Total | Executables | Object files | `.rlib` | `.rmeta` | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Before | 1,133.6 | 685.5 | 271.1 | 100.7 | 50.8 | 25.7 |
| After | 1,088.0 | 639.9 | 271.1 | 100.7 | 50.8 | 25.7 |

One test, `sync_mutex`:

| | Size, bytes | Exported symbols | Symbol table entries |
| --- | ---: | ---: | ---: |
| Before | 3,806,328 | 3,185 | 9,105 |
| After | 3,499,368 | 0 | 9,105 |

Times, in seconds:

| | Before, wall | After, wall | Before, CPU | After, CPU |
| --- | ---: | ---: | ---: | ---: |
| Clean build of all test targets | 18.28 | 14.78 | 108.88 | 107.72 |
| Rebuild of the library | 1.15 | 1.12 | 1.00 | 0.99 |
| Rebuild of the library and one test | 1.38 | 1.39 | 1.81 | 1.78 |

The wall time of the clean build follows the machine's load, not the change: its three runs were 18.3, 14.6 and
18.3 s before and 16.4, 13.4 and 14.8 s after, and the CPU times differ by 1%.

## Checks

- tokio's tests, built and run with both: 190 test binaries, 1,606 tests passed and none failed, the same before
  and after. `fifo_multiple_writes` (`net_unix_pipe`) was left out of both runs: in a first run of the "before"
  build it did not finish within ten minutes. Run on its own it passes, three times of three, with the "after"
  build and with stock rustc; why it hung once in the full run is not known.
- A program that panics three calls deep, built by the driver with `-g`: no exported symbol, and the backtrace
  names the three functions.
- The same program with `-Zexport-executable-symbols` exports `_main` and its `#[no_mangle]` function.

## Limits

- **A program that needs its exports and does not say so** fails where it looks a symbol up, at run time. It has
  to be built with `-Zexport-executable-symbols`; on Linux it needs the same already.
- **The linker has to know `-no_exported_symbols`.** One that does not refuses the link. It was checked with the
  linker of this machine (`ld-27106.1`) only; which Xcode first had the option was not looked up.
- **Where the driver does not apply the rule**, the executable keeps its exports: a chosen linker, a crate type
  that only the source file names, a command line in a response file.
- **Only measured on macOS arm64**, the one Apple target zrust supports.
