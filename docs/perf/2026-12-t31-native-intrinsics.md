---
title: "T31: intrinsics with a body of their own, built in place (unoptimized builds)"
tags:
  - zrust
  - research
---

# T31: intrinsics with a body of their own, built in place (unoptimized builds)

After T30 ([`2026-12-t30-fused-branches.md`](2026-12-t30-fused-branches.md)), zjit called the body `core` has for an
intrinsic such as `rotate_left`, `integer_min` or `cold_path`, and that body often called another function for a
single shift or comparison. LLVM builds these intrinsics itself at every optimization level. Now zjit builds them too:
`lowerWithoutFallback` in `src/codegen/zjit/body.zig`, described in
[`ZJIT.md`](../ZJIT.md#how-a-body-is-lowered). For a type zjit does not take (a 128-bit integer, `f16`, a swap of
more than 64 bytes), it still calls the body, so no unit is newly refused.

## Calls left

These are the calls to `core::intrinsics::*` bodies in the twelve executables, counted from their disassembly
(`objdump -d`, `bl` to a symbol in `core::intrinsics`):

| | zrust before (T30) | zrust after |
| --- | ---: | ---: |
| Calls to an intrinsic's body | 140 | 59 |
| … of them in `hashmap` | 59 | 59 |

Every call that is left is in `hashmap`. Its `hashbrown` code uses 64-bit NEON vectors (`uint8x8_t`), which zjit
refuses (it has 128-bit vectors only), so the unit is built by zrust-codegen's LLVM path. That path calls the bodies
too. Its build of `hashmap` runs 4.4 times as long as stock rustc's, which is also LLVM at opt-level 0, for reasons not looked into yet.

## Forge's benchmark programs

The same twelve programs and flags as T29 and T30 (`-C opt-level=0 -C panic=abort -C debuginfo=0`), three
interleaved runs. The table gives the median CPU time of a run, in seconds. Every run printed what stock rustc's build
printed.

| Program | stock rustc | zrust before (T30) | zrust after | Forge | after / before |
| --- | ---: | ---: | ---: | ---: | ---: |
| binary_trees | 2.920 | 3.600 | 3.571 | 2.597 | 0.99 |
| dyn_dispatch | 2.627 | 8.347 | 4.626 | 2.693 | 0.55 |
| fannkuch | 1.244 | 4.242 | 2.596 | 1.498 | 0.61 |
| hashmap | 0.796 | 3.474 | 3.489 | 0.924 | 1.00 |
| mandelbrot | 2.743 | 3.001 | 3.008 | 0.849 | 1.00 |
| matmul | 2.488 | 3.593 | 3.591 | 2.269 | 1.00 |
| nbody | 1.321 | 2.592 | 2.303 | 0.680 | 0.89 |
| push_bytes | 4.680 | 4.955 | 4.939 | 3.636 | 1.00 |
| sieve | 1.038 | 1.645 | 1.606 | 0.872 | 0.98 |
| sort | 4.753 | 8.440 | 8.598 | 4.306 | 1.02 |
| spectral_norm | 1.717 | 3.485 | 3.280 | 1.148 | 0.94 |
| strings | 0.395 | 0.644 | 0.612 | 0.370 | 0.95 |

`dyn_dispatch` takes 45% less time: its hash mixes with `rotate_left`, which used to be three calls deep.
`fannkuch` gains 39% from the swaps of `reverse` and `max`, `nbody` 11% from `sqrt`. `sort` does not change: its comparisons
are calls of `PartialOrd::lt` and `Ord::cmp`, which LLVM inlines (`#[inline(always)]` callees and the
`AlwaysInliner`) and zjit calls. That inlining and `hashmap`'s vectors are what is left between zrust's unoptimized
builds and stock rustc's.

## Compiling

| | stock rustc | zrust before | zrust after | Forge |
| --- | ---: | ---: | ---: | ---: |
| Compile CPU, median of 12 programs | 0.252 s | 0.245 s | 0.250 s | 0.246 s |
| Compile CPU, sum | 3.181 s | 3.057 s | 3.019 s | 3.020 s |
| Peak RSS of a compile, median | 103.0 MiB | 107.2 MiB | 107.1 MiB | 95.8 MiB |
| Executable size, median | 514,668 B | 534,860 B | 533,948 B | 485,268 B |
| Executable size, sum | 6,308,008 B | 6,611,344 B | 6,589,024 B | 5,962,504 B |

Compile time does not change beyond noise. The executables are 0.3% smaller.

## Correctness

- `mise run test`, with the new `tests/run-pass/native_intrinsics.rs` (`zjit: strict`). It covers rotations of
  8 to 64 bits, signed and unsigned, by 0, 1, the width less one, the width and past it. It covers funnel shifts both
  ways at 8 and 64 bits, including a shift of 0, and a rotated narrow value read back with its sign. It covers
  `min`, `max` and `clamp`, signed and unsigned, narrow and wide; `select_unpredictable` of a scalar, a struct of
  24 bytes and a `String`; swaps of 3, 16 and 24 bytes and of 128 bytes (where the body is still called); and `sqrt`
  of `f32` and `f64`, including -1 and 0. The expected output is stock rustc's. In the zjit build, no call to an
  intrinsic's body is left.
- `scripts/difftest.py` (pull request #58): seed 3, 400 programs, and seed 2, 300 programs. No mismatch, and the
  same counts as T30: seed 3 `zjit-O0` 90 compiled and 310 refused, `auto-O0` 638 zjit units and 535 LLVM units; seed
  2 `auto-O0` 450 and 415. The errors are the two bugs on `main` that #56 and #57 fix (`saturating_add` and
  `saturating_sub` of `i128`; constant indices past the end of an array under `-Zmir-opt-level=2`).

## Host and commands

Apple M3 Max (16 cores, 64 GiB), macOS 27.0.1. The load average was 7 to 19 from other work on the host; the runs
are interleaved. zrust before is T30 (`053d9e1`, pull request #62). Stock rustc is `nightly-2026-11-24`; Forge is
`7c42b09e87f35f09ba536f9d76fa8e2b1b920615` on `nightly-2026-11-13`.

```sh
mise run build
python3 docs/perf/data/t29/measure.py 3 t30   # T29's script, built against T30 (053d9e1713ba)
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --verify 1 --configs zjit-O0,zjit-O0-g,zjit-O0-mir2,auto-O0
python3 scripts/difftest.py --seed 2 --count 300 --jobs 8 --verify 1 --configs zjit-O0,auto-O0
```

Raw data: [`data/t31/measure.json`](data/t31/measure.json).
