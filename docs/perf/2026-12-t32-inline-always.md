---
title: "T32: #[inline(always)] callees lowered in place (unoptimized builds)"
tags:
  - zrust
  - research
---

# T32: `#[inline(always)]` callees lowered in place (unoptimized builds)

LLVM runs its `AlwaysInliner` at every optimization level. rustc gives an `#[inline(always)]` function a copy in each
caller's unit even at opt-level 0, so that LLVM can inline it. After T31
([`2026-12-t31-native-intrinsics.md`](2026-12-t31-native-intrinsics.md)), zjit still called each such copy:
`<u64 as PartialOrd>::lt` in a sort, `wrapping_add` and `rotate_left` in a hash, `Range::next` in every `for` loop.
Now zjit lowers the callee's body in place of the call (`inlinable` and `lowerInlined` in
`src/codegen/zjit/body.zig`, described in [`ZJIT.md`](../ZJIT.md#how-a-body-is-lowered)).

rustc's MIR inliner (`-Zinline-mir`) is no substitute. It runs before monomorphization, where the `T::lt` that
`core`'s generic sort calls is not yet a function. With it, only callees the user's crate names itself are inlined.

## Forge's benchmark programs

The same twelve programs and flags as T29 to T31 (`-C opt-level=0 -C panic=abort -C debuginfo=0`), three interleaved
runs. The table gives the median CPU time of a run, in seconds. Every run printed what stock rustc's build printed.

| Program | stock rustc | zrust before (T31) | zrust after | Forge | after / before |
| --- | ---: | ---: | ---: | ---: | ---: |
| binary_trees | 2.955 | 3.581 | 3.561 | 2.539 | 0.99 |
| dyn_dispatch | 2.655 | 4.735 | 3.966 | 2.669 | 0.84 |
| fannkuch | 1.212 | 2.629 | 2.581 | 1.483 | 0.98 |
| hashmap | 0.648 | 3.366 | 3.329 | 0.805 | 0.99 |
| mandelbrot | 2.732 | 3.010 | 2.968 | 0.825 | 0.99 |
| matmul | 2.538 | 3.600 | 3.586 | 2.244 | 1.00 |
| nbody | 1.345 | 2.243 | 2.318 | 0.645 | 1.03 |
| push_bytes | 4.607 | 4.918 | 4.965 | 3.643 | 1.01 |
| sieve | 0.992 | 1.567 | 1.523 | 0.832 | 0.97 |
| sort | 4.619 | 8.532 | 8.188 | 4.300 | 0.96 |
| spectral_norm | 1.674 | 3.218 | 3.260 | 1.140 | 1.01 |
| strings | 0.390 | 0.605 | 0.623 | 0.389 | 1.03 |

`dyn_dispatch` takes 16% less time and `sort` 4% less; the rest move within noise. Instructions retired and cycles
of one run (`/usr/bin/time -l`), in billions:

| | stock rustc | zrust before | zrust after | Forge |
| --- | ---: | ---: | ---: | ---: |
| `dyn_dispatch` instructions | 48.17 | 97.44 | 85.29 | 41.68 |
| `dyn_dispatch` cycles | 9.27 | 16.98 | 14.13 | 9.46 |
| `sort` instructions | 73.18 | 153.66 | 151.87 | 64.85 |
| `sort` cycles | 16.41 | 30.45 | 29.09 | 15.22 |

## What is left

In the hot functions of `dyn_dispatch` and `sort`, the calls left are the ones stock rustc's build makes too:
`Step::forward_unchecked` and the precondition checks. zrust's builds still retire 1.8 and 2.1 times the
instructions. The gap is in the code zjit makes for each function, visible in
`Range::spec_next` side by side with stock rustc's:

- copies between registers that the allocator does not coalesce: two or three `mov`s per value moved;
- the address of a frame slot made in a register (`mov x1, sp`) before every load or store of it, where LLVM uses
  `sp`-relative addressing;
- a comparison whose boolean is the result of a call, now inlined, still a branch to a 1 or a 0, since the
  `switchInt` on it is in the caller's next block (`fusible` looks at one block);
- four callee-saved registers saved and restored by every function that calls another.

The first, second and fourth are zjit's own code generator (`pyrlyn/zjit`, pinned at v0.4.0), not this lowering.
The precondition checks of `ptr::copy_nonoverlapping` and the like (`is_aligned_to`,
`maybe_is_nonoverlapping`) are where `sort` spends most of its time. They are `#[inline]`, not `#[inline(always)]`,
and stock rustc's unoptimized build calls them too.

## Compiling

| | stock rustc | zrust before | zrust after | Forge |
| --- | ---: | ---: | ---: | ---: |
| Compile CPU, median of 12 programs | 0.247 s | 0.236 s | 0.239 s | 0.247 s |
| Compile CPU, sum | 2.915 s | 2.939 s | 2.876 s | 3.029 s |
| Peak RSS of a compile, median | 103.5 MiB | 107.2 MiB | 107.2 MiB | 95.7 MiB |
| Executable size, median | 514,668 B | 533,948 B | 533,860 B | 485,268 B |
| Executable size, sum | 6,308,008 B | 6,589,040 B | 6,582,400 B | 5,962,504 B |

Compile time and peak RSS do not change. The executables are 0.1% smaller: the callee's body is about as large as
the call and the moves around it that it replaces.

## Correctness

- `mise run test`, with the new `tests/run-pass/inline_always.rs` (`zjit: strict`, debug info on). It covers:
  - callees with loops and branches;
  - results in a register, in a pair kept in two registers, in memory and of no size;
  - arguments moved and borrowed, and a pair passed in and out;
  - a closure called through `Fn` with its spread tuple;
  - callees that call each other, and one that calls itself, where only the first level is inlined;
  - a panic out of an inlined bounds check that runs the caller's drop and is caught;
  - a generic iterator from `core`.

  The expected output is stock rustc's. `tests/run-pass/line_tables.rs` still matches stock rustc's lines and
  columns.
- `scripts/difftest.py` (pull request #58), seed 3 (400 programs) and seed 2 (300 programs): no mismatch, and the
  same counts as T31. Seed 3: `zjit-O0` compiled 90 and refused 310; `auto-O0` gave zjit 638 units and LLVM 535.
  Seed 2: `auto-O0` gave zjit 450 and LLVM 415. The errors are the two bugs on `main` that #56 and #57 fix.

  The first run of these seeds found a bug: an argument or result of a pair type that `registerLocals` kept in two
  registers was copied as bytes. It failed 92 of seed 3's `zjit-O0` builds as an inconsistent ZRMIR and miscompiled
  none. `write` now copies such a pair half by half, and `inline_always.rs` passes one in and out.

## Host and commands

Apple M3 Max (16 cores, 64 GiB), macOS 27.0.1. The load average was 5 to 10; the runs are interleaved. zrust before
is T31 (`10e4996`, pull request #63). Stock rustc is `nightly-2026-11-24`; Forge is
`7c42b09e87f35f09ba536f9d76fa8e2b1b920615` on `nightly-2026-11-13`.

```sh
mise run build
python3 docs/perf/data/t29/measure.py 3 t31   # T29's script, built against T31 (10e49965640e)
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --verify 1 --configs zjit-O0,zjit-O0-g,zjit-O0-mir2,auto-O0
python3 scripts/difftest.py --seed 2 --count 300 --jobs 8 --verify 1 --configs zjit-O0,auto-O0
/usr/bin/time -l <executable>    # instructions retired and cycles elapsed
```

Raw data: [`data/t32/measure.json`](data/t32/measure.json).
