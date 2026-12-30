---
title: "T28: optimization across codegen units and crates, measured"
tags:
  - zrust
  - research
---

# T28: optimization across codegen units and crates, measured

Evidence for [`CROSS_CGU.md`](../CROSS_CGU.md) (pyrlyn/zrust#53). Raw data in [`data/t28/`](data/t28/).

## Setup

| | |
| --- | --- |
| Host | Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1; shared (load average 13.0 to 15.6 during the timed runs) |
| rustc | `rustc 1.102.0-nightly (20fe935d5 2026-11-23)`, the pinned `nightly-2026-11-24` |
| zrust | `main` at `688bacca2d4666fd0ed7ca20bf619b5194988581` with this pull request; zjit v0.4.0 `e47aa89` |

## `-C lto` with two crates

`tests/multi-crate` (a library and a program, built as Cargo builds them, one compilation per crate), `-O`:

| `-C lto` | stock rustc | zrust before | zrust after |
| --- | --- | --- | --- |
| unset (crate-local ThinLTO in stock) | runs, prints the expected output | the same | the same |
| `off` | runs | runs | runs |
| `thin` | runs | **link fails**: undefined `dep::scale`, `dep::checked`, `__rdl_dealloc` (the objects of `dep` and std left out) | refused before compiling, exit 1, message names `-C lto=off` |
| `fat` | runs | **link fails**, the same symbols | refused the same way |
| `fat`, library alone (`--crate-type rlib`) | builds | builds | builds |
| `thin` with `-C linker-plugin-lto` | link fails (no plugin for this LLVM in Apple's linker) | link fails | link fails |

## Across units within a crate

[`cgu_bench.rs`](data/t28/cgu_bench.rs): a hash, an open-addressing table and a fold in three modules, so in
three CGUs of an optimized build, with the hot loop calling across them. Each configuration compiled 7 times,
interleaved, then each program run 7 times, interleaved ([`measure.py`](data/t28/measure.py),
[`cgu_bench.json`](data/t28/cgu_bench.json)). Medians; no `ZRUST_*` variable set (no object cache). All twelve
builds print `2b9c983a2c264891 4000000`.

| Configuration | Compile wall | Compile CPU | Peak RSS | Executable, bytes | Run (range) |
| --- | ---: | ---: | ---: | ---: | --- |
| `stock -O` | 0.208 s | 0.249 s | 102.3 MiB | 473,848 | 0.090 s (0.083 to 0.305) |
| `stock -O cgu=1` | 0.227 s | 0.261 s | 102.3 MiB | 473,856 | 0.091 s (0.084 to 0.285) |
| `zrust -O` | 0.253 s | 0.291 s | 106.0 MiB | 473,848 | 0.091 s (0.086 to 0.365) |
| `zrust -O cgu=1` | 0.218 s | 0.292 s | 105.9 MiB | 473,856 | 0.091 s (0.083 to 0.349) |
| `stock -O0` | 0.174 s | 0.247 s | 100.1 MiB | 495,624 | 0.729 s (0.692 to 0.991) |
| `zrust -O0` | 0.177 s | 0.238 s | 104.6 MiB | 498,200 | 1.827 s (1.657 to 1.913) |

No call from the program to its own `mix`, `insert` or `fold` is left in any optimized build, stock or zrust, with
16 units or one (`objdump -d`, `bl` to a symbol of the crate): rustc's MIR inliner had inlined them before
partitioning. So stock rustc's crate-local ThinLTO had nothing left to do here, and zrust's per-unit pipeline gives
the same code size and run time. The unoptimized builds keep every call; zjit's code is 2.5 times as slow as LLVM's
`-O0` here, which is zjit's code quality (#55), not a boundary between units.

This is one small program; it shows that the boundary costs nothing where the MIR inliner reaches, not that it
never does. The next one shows where it does.

### A call the MIR inliner leaves

[`units_bench.rs`](data/t28/units_bench.rs): a loop in one module blends pixels with a function of another, which
asserts something about its argument. That makes it no leaf, so the MIR inliner leaves the call and rustc puts the
function in the unit of its own module. The same script (`measure.py 7 units_bench`), 7 compiles and 7 runs,
interleaved, medians; the machine was busy (load average 69 to 102), so compile times say little here
([`units_bench.json`](data/t28/units_bench.json)). Every build prints `48800000 520208`.

| Configuration | Compile wall | Peak RSS | Executable, bytes | Run (range) |
| --- | ---: | ---: | ---: | --- |
| `stock -O` | 1.037 s | 105.5 MiB | 473,864 | 0.086 s (0.061 to 0.241) |
| `stock -O cgu=1` | 1.230 s | 105.9 MiB | 473,872 | 0.096 s (0.068 to 0.235) |
| `stock -O cgu=16` | 1.044 s | 115.8 MiB | 473,920 | 0.072 s (0.061 to 0.234) |
| `stock -O cgu=16 lto=off` | 0.847 s | 126.6 MiB | 492,376 | 0.923 s (0.773 to 1.076) |
| `zrust -O` | 1.306 s | 100.0 MiB | 473,864 | 0.078 s (0.062 to 0.283) |
| `zrust -O cgu=1` | 1.042 s | 100.0 MiB | 473,872 | 0.089 s (0.065 to 0.298) |
| `zrust -O cgu=16` | 0.994 s | 99.6 MiB | 492,704 | **0.953 s** (0.769 to 1.137) |

With sixteen units the call stays in zrust's program, as it does in stock's without LTO; with one it is inlined, the
check goes away and the loop is vectorized: ten times as fast, and as fast as stock. Stock's local ThinLTO does the
same for sixteen units. Without a number (`-O` alone) rustc merges the units of so small a crate into one, so the
difference needs a crate large enough to be split, or a number.

## Multi-crate differential tests

`zig build test` builds `tests/multi-crate` in six ways and checks that each prints what stock rustc's build
prints: stock rustc; zjit alone (`ZRUST_BACKEND=zjit`, both crates native); zrust `-O`; zrust `-O` with one codegen
unit; a zjit library linked into an LLVM program; an optimized LLVM library linked into a zjit program. The
program calls across the crate boundary a function it may inline and one it may not (`#[inline(never)]`), a
generic, reads a static of the library, calls its `#[no_mangle] extern "C"` function, and catches a panic of the
library with its own `catch_unwind`.

### Edits across two crates

`tests/support/edit-kinds.sh` (`zig build test-edit-kinds`) rebuilds a library and the program that uses it with
Cargo, incrementally, after an edit of a function body, a new public function, an edit of a generic, an `#[inline]`
function, a constant and a macro, and after every edit is taken back; the program must print what the source says
each time. It runs strict (every unit native) and with `--release`, where code of the library is inlined into the
program.

The optimized run found that zrust reused no unit there: rustc calls an unchanged unit of an optimized crate
`PreLto`, because its own backend may have to run local ThinLTO on it again, and the shim compiled those units anew.
ZRust runs no LTO, so their objects are as good as any. They are now reused.

### Line tables

`tests/support/line-coverage.py` (`zig build test-line-coverage`) builds the two crates with `-g` and compares the
lines of their sources that have code, read from the program's dSYM. Unoptimized, stock rustc has 14 such lines, and
zjit's and LLVM's builds have the same 14. Optimized with one unit, stock has 12 and zrust 11: `let mut acc = 0u64;`
has no instruction of its own, which is the optimizer's choice and is printed, not judged.

## Tokio: sixteen units and one

[`tokio_units.py`](data/t28/tokio_units.py) builds Tokio's library with its unit tests, `--release`, with all
features, and then edits the body of `fastrand_n` six times under `-C incremental`. The compilers take turns at every
edit. "Before" and "after" are this pull request's base and head, both built with `-Doptimize=ReleaseFast`
([`tokio_units.csv`](data/t28/tokio_units.csv)). Other work kept the machine busy (load average 19 to 50), so the
CPU time of the build says more than its wall time. The clean builds are one run each. All 171 unit tests pass in all six
configurations.

| | stock rustc | zrust before | zrust after |
| --- | ---: | ---: | ---: |
| **16 units**: clean, wall / CPU | 28.3 / 69.1 s | 11.4 / 62.0 s | 10.9 / 61.8 s |
| clean with incremental data | 14.7 / 69.7 s | 11.5 / 62.1 s | 10.8 / 62.3 s |
| nothing changed, wall | 0.22 s | 0.14 s | 0.22 s |
| body edit, median of 6, wall | 3.33 s | 4.05 s | **2.99 s** |
| body edit, median of 6, CPU (range) | 13.0 s (12.9 to 16.3) | 18.0 s (17.9 to 18.2) | **5.2 s** (5.1 to 11.8) |
| units reused after an edit | not reported | 0 of 16 | 12 of 16, 5 of 16 after the first |
| test executable, bytes | 2,637,632 | 3,028,448 | 3,028,448 |
| **1 unit**: clean, wall / CPU | 19.9 / 54.1 s | 23.2 / 60.6 s | 22.6 / 60.0 s |
| clean with incremental data | 21.7 / 56.5 s | 25.5 / 63.3 s | 25.1 / 62.7 s |
| nothing changed, wall | 0.11 s | 0.17 s | 0.16 s |
| body edit, median of 6, wall / CPU | 14.6 / 15.0 s | 17.9 / 18.1 s | 17.9 / 18.1 s |
| test executable, bytes | 2,212,032 | 2,382,352 | 2,382,352 |

- Reusing unchanged units saves 71 % of the CPU time of a rebuild after an edit with sixteen units. Before, zrust's
  rebuild cost more than stock's; now it costs less.
- One unit makes the executable 21 % smaller and the rebuild after an edit six times as long, because the whole crate is
  compiled again. That is why it stays a choice of whoever builds and is not zrust's default.
- With one unit, a rebuild after an edit takes zrust 20 % more CPU time than stock rustc. This pull request does not
  change that.

## Reproduce

```sh
mise run build
zig build test --summary all 2>&1 | grep -E "multi-crate|lto"
python3 docs/perf/data/t28/measure.py 7   # 7 runs each; builds in a new temporary directory and writes cgu_bench.json there
python3 docs/perf/data/t28/measure.py 7 units_bench
python3 docs/perf/data/t28/tokio_units.py <tokio checkout> <work directory> 6 stock=<rustc> base=<zrust-rustc> new=<zrust-rustc>
```
