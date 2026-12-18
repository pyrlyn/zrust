---
title: "T29: scalar locals in registers (unoptimized builds)"
tags:
  - zrust
  - research
---

# T29: scalar locals in registers (unoptimized builds)

zjit used to give every MIR local a frame slot and load or store it at every use. zjit's optimizer leaves a function
compiled into an object as it is, so a loop counter stayed in memory. Now a scalar local that the body only reads and
assigns is a virtual register of its own (`registerLocals` in `src/codegen/zjit/body.zig`, described in
[`ZJIT.md`](../ZJIT.md#how-a-body-is-lowered)).

## Run time against stock rustc and Forge

Forge's twelve single-file benchmark programs ([0xtlt/forge](https://github.com/0xtlt/forge) at
`7c42b09e87f35f09ba536f9d76fa8e2b1b920615`, `bench/programs`), each compiled by four code generators with
`-C opt-level=0 -C panic=abort -C debuginfo=0 --edition 2021`, then run three times, interleaved. The table gives
the median CPU time of a run (user plus system, `wait4`), in seconds. Every run printed what stock rustc's build
printed.

| Program | stock rustc | zrust before | zrust after | Forge | after / before |
| --- | ---: | ---: | ---: | ---: | ---: |
| binary_trees | 2.930 | 5.473 | 3.780 | 2.608 | 0.69 |
| dyn_dispatch | 2.598 | 16.470 | 9.404 | 2.673 | 0.57 |
| fannkuch | 1.225 | 8.425 | 4.288 | 1.490 | 0.51 |
| hashmap | 0.808 | 3.466 | 3.499 | 0.940 | 1.01 |
| mandelbrot | 2.697 | 5.521 | 3.108 | 0.847 | 0.56 |
| matmul | 2.505 | 5.780 | 3.896 | 2.288 | 0.67 |
| nbody | 1.318 | 4.863 | 2.656 | 0.681 | 0.55 |
| push_bytes | 4.644 | 9.433 | 5.303 | 3.605 | 0.56 |
| sieve | 1.006 | 2.527 | 1.624 | 0.868 | 0.64 |
| sort | 4.701 | 15.801 | 8.436 | 4.304 | 0.53 |
| spectral_norm | 1.693 | 9.619 | 3.791 | 1.165 | 0.39 |
| strings | 0.373 | 1.248 | 0.630 | 0.373 | 0.50 |

Eleven of the twelve programs run 1.4 to 2.5 times faster than before. `hashmap` does not move: its time is
in `hashbrown`'s generic code, whose locals are borrowed or reached into. zrust's unoptimized code is still
slower than stock rustc's and Forge's in every program. What is left is visible in the machine code of a counting loop:
each comparison is a branch diamond that makes a 0 or 1, which is then compared again, and the `(result, overflow)`
pair of every checked addition goes through a frame slot. Those are the next steps.

## Compiling

| | stock rustc | zrust before | zrust after | Forge |
| --- | ---: | ---: | ---: | ---: |
| Compile CPU, median of 12 programs | 0.276 s | 0.257 s | 0.260 s | 0.275 s |
| Compile CPU, sum | 3.331 s | 3.281 s | 3.240 s | 3.323 s |
| Peak RSS of a compile, median | 103.3 MiB | 107.1 MiB | 107.2 MiB | 95.8 MiB |
| Executable size, median | 514,668 B | 543,132 B | 534,860 B | 485,268 B |
| Executable size, sum | 6,308,008 B | 6,727,024 B | 6,627,840 B | 5,962,504 B |

Compile time does not change: the analysis is one pass over the MIR of a body. The executables are 1.5% smaller,
because loads and stores of locals are gone. Peak RSS of a run is 111 MiB for every build: `binary_trees` dominates it.

## Correctness

- `mise run test`: every `tests/run-pass` program, with the new `tests/run-pass/register_locals.rs` (`zjit: strict`):
  narrowing stores, sign extension, `f32`/`f64` accumulators, raw and shared pointers held in locals, counters that
  live across calls with a cleanup block, and a local read after `catch_unwind` returns.
- The differential run of `scripts/difftest.py` from pull request #58, seed 3, 400 generated programs: no mismatch.
  `zjit-O0` and `zjit-O0-g` compile 90 and refuse 310, as before. `auto-O0` gives zjit 638 units and LLVM 535, as
  before. The errors it reports (`saturating_add`/`saturating_sub` of `i128`, constant indices past the end of an
  array under `-Zmir-opt-level=2`) are the two bugs on `main` that pull requests #57 and #56 fix.

## Host and commands

Apple M3 Max (16 cores, 64 GiB), macOS 27.0.1 (arm64). Load average 12 to 18 from other work on the host, the same for every build because
the runs are interleaved. zrust before: `main` at `688bacc`; after: this branch. Stock rustc
`nightly-2026-11-24`; Forge on `nightly-2026-11-13`, the nightly it pins.

```sh
mise run build
python3 docs/perf/data/t29/measure.py 3     # Forge checked out and built next to zrust: see the script
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --verify 1 --configs zjit-O0,zjit-O0-g,zjit-O0-mir2,auto-O0
```

Raw data: [`data/t29/measure.json`](data/t29/measure.json), every compile and run with wall, CPU, peak RSS, size, the
hash of the output, and the load average.
