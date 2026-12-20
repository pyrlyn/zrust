---
title: "T30: branches on comparisons, checked arithmetic in registers (unoptimized builds)"
tags:
  - zrust
  - research
---

# T30: branches on comparisons, checked arithmetic in registers (unoptimized builds)

After T29 ([`2026-12-t29-register-locals.md`](2026-12-t29-register-locals.md)) a counting loop built by zjit still
made every comparison into a 0 or 1 through a branch diamond, then compared that with 0. Every checked `+`, `-` and `*`
also stored its result and overflow flag in a frame slot, loaded the flag back and branched on it. Now:

- a block that ends in a `switchInt` or `assert` on a comparison only it reads branches on the comparison;
- the pair a checked operator writes is two registers;
- its flag is never made when only the `assert` after it reads it.

See [`ZJIT.md`](../ZJIT.md#how-a-body-is-lowered).

## A loop without calls

[`data/t30/loops.rs`](data/t30/loops.rs): two nested counting loops, a bounds-checked index, a comparison and checked
additions (200,000 × 1,024 iterations). All four builds print the same total. Three runs each, interleaved,
`-C opt-level=0 -C panic=abort -C debuginfo=0`; user time and instructions retired from `/usr/bin/time -l`.

| Build | User time | Instructions retired |
| --- | ---: | ---: |
| stock rustc (LLVM 23, O0) | 0.50–0.52 s | 6.99 × 10⁹ |
| zrust before (T29) | 0.80–0.82 s | 15.28 × 10⁹ |
| zrust after | 0.38 s | 9.24 × 10⁹ |
| Forge | 0.18 s | 2.99 × 10⁹ |

The loop takes half the time it took, and less than stock rustc's unoptimized build. The machine code of the inner
loop now has no stack traffic and no diamonds, only the copies between registers that zjit's allocator leaves.

## Forge's benchmark programs

The same twelve programs as T29, on the same flags, three interleaved runs: median CPU time of a run, in seconds.
Every run printed what stock rustc's build printed.

| Program | stock rustc | zrust before (T29) | zrust after | Forge | after / before |
| --- | ---: | ---: | ---: | ---: | ---: |
| binary_trees | 2.953 | 3.739 | 3.652 | 2.620 | 0.98 |
| dyn_dispatch | 2.619 | 9.407 | 8.344 | 2.674 | 0.89 |
| fannkuch | 1.225 | 4.280 | 4.251 | 1.501 | 0.99 |
| hashmap | 0.812 | 3.474 | 3.499 | 0.891 | 1.01 |
| mandelbrot | 2.716 | 3.127 | 3.021 | 0.852 | 0.97 |
| matmul | 2.520 | 3.784 | 3.588 | 2.267 | 0.95 |
| nbody | 1.364 | 2.682 | 2.556 | 0.658 | 0.95 |
| push_bytes | 4.581 | 5.321 | 4.944 | 3.603 | 0.93 |
| sieve | 1.020 | 1.655 | 1.619 | 0.870 | 0.98 |
| sort | 4.699 | 8.633 | 8.399 | 4.322 | 0.97 |
| spectral_norm | 1.673 | 3.809 | 3.450 | 1.166 | 0.91 |
| strings | 0.380 | 0.626 | 0.613 | 0.372 | 0.98 |

These programs gain 1 to 11%. Their time goes to calls, not to loops in one body. `dyn_dispatch` retires 2.8 times
the instructions of stock rustc's build at a similar rate per cycle.

- LLVM inlines `#[inline(always)]` callees even at opt-level 0: `wrapping_add`, `rotate_left`, `PartialOrd::lt` on
  integers, `Box::new`. zjit calls each one.
- LLVM implements several intrinsics itself where zjit calls their fallback bodies in `core`: `rotate_left` goes
  through `unchecked_funnel_shl`, `disjoint_bitor` and an `unchecked_add` precondition check.
- Across the twelve programs, the intrinsics with fallback bodies are `cold_path`, `integer_min`/`integer_max`,
  `sqrt`, `typed_swap_nonoverlapping`, `select_unpredictable`, `rotate_left`, `unchecked_funnel_shl`,
  `disjoint_bitor` and `is_val_statically_known`.

These are the next steps.

## Compiling

| | stock rustc | zrust before | zrust after | Forge |
| --- | ---: | ---: | ---: | ---: |
| Compile CPU, median of 12 programs | 0.258 s | 0.251 s | 0.248 s | 0.259 s |
| Peak RSS of a compile, median | 103.4 MiB | 107.2 MiB | 107.2 MiB | 95.7 MiB |
| Executable size, sum | 6,308,008 B | 6,627,856 B | 6,611,328 B | 5,962,504 B |

## Correctness

- `mise run test`, with the new `tests/run-pass/fused_branches.rs`: `zjit: strict`, overflow checks on, every
  condition code on signed, unsigned, narrow and pointer operands, both directions of a `switchInt`, overflow of
  `+`, `-` and `*` at 8, 16 and 64 bits caught as panics, and an out-of-bounds index. The expected output is stock
  rustc's.
- `scripts/difftest.py` (pull request #58): seed 3, 400 programs, and seed 2, 300 programs. No mismatch. Refusals and
  units are the same as on `main`: seed 3 `zjit-O0` 90 compiled and 310 refused, `auto-O0` 638 zjit units and 535 LLVM
  units; seed 2 `auto-O0` 450 and 415. The errors are again only the two `main` bugs that #56 and #57 fix.

## Host and commands

Apple M3 Max (16 cores, 64 GiB), macOS 27.0.1. Load average 10 to 30 from other work on the host; the runs are
interleaved. zrust before is T29 (`6021843`, pull request #61). Stock rustc `nightly-2026-11-24`; Forge
`7c42b09e87f35f09ba536f9d76fa8e2b1b920615` on `nightly-2026-11-13`.

```sh
mise run build
python3 docs/perf/data/t29/measure.py 3 t29   # T29's script, built against T29 (602184385ed1)
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --verify 1 --configs zjit-O0,zjit-O0-g,zjit-O0-mir2,auto-O0
python3 scripts/difftest.py --seed 2 --count 300 --jobs 8 --verify 1 --configs zjit-O0,auto-O0
```

Raw data: [`data/t30/measure.json`](data/t30/measure.json).
