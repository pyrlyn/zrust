---
title: "SIMD intrinsics from scalar operations: no unit of a tokio test build left for LLVM"
tags:
  - zrust
  - research
---

# SIMD intrinsics from scalar operations: no unit of a tokio test build left for LLVM

Measurements for T33, against the branch it is built on (T25, `91f2312`). Before it, 22 of the 1031 codegen units of
a clean build of tokio's tests went to LLVM, every one for a SIMD intrinsic zjit had no form for, or for an enum whose
tag is a niche of a 128-bit integer. T33 builds those intrinsics from scalar operations and reads that tag in both
halves.

## Summary

- **Units for LLVM: 22 → 0** of 1031 (`ZRUST_ZJIT_VERBOSE=1`). No `zrust-codegen` of the build compiles with LLVM.
- **Code generation of the whole build: −7.6% instructions, −11.7% CPU** (221.3 → 204.5 billion instructions,
  12.25 → 10.82 s, the code generator run over the kept ZRMIR of all units on one thread). The 22 units alone take
  1.77 s with LLVM and 0.28 s with zjit, each of them four to six times fewer instructions.
- **The clean build: −1.9% CPU** (median of six, 118.6 → 116.4 s), which is what 1.4 s of code generation is of a
  build whose time is rustc's front end. The wall time of the build does not tell the two apart on this machine, see
  below.
- **Target directory: +0.19%** (1,096.9 → 1,099.0 MB). The object files are 1.6 MB smaller, the 190 test executables
  5.3 MB larger: the ordinary functions of a unit are about 45% larger from zjit than from LLVM at `-O0` (on this
  branch zjit does not inline `#[inline(always)]`, which T32 adds on another branch), and two of the 22 units are
  tokio's own, linked into every test executable. The SIMD functions themselves are 6% larger than LLVM's.
- tokio's own tests pass when built this way: 1606 tests in 190 executables, none failed.

## Setup

- Apple M3 Max (16 cores, 64 GB), macOS 27.0.1. The machine was shared with other builds during the measurements
  (load average 18 to 42), which is why the wall times are not used for a conclusion.
- tokio `0dfdc6ac`, `cargo test -p tokio --features full --lib --tests --no-run` with Cargo 1.100.0,
  `CARGO_INCREMENTAL=0`, a new target directory per build, rustc `nightly-2026-11-24`, zjit `a974fc33`.
- "T25" is `zig build` of `91f2312`, "T33" the same with this change; `RUSTC` is the `zrust-rustc` of each.

## Which units went to LLVM, and why

On T25, by refusal (`ZRUST_ZJIT_VERBOSE=2`; a unit can have several):

| Refusal | Units | Sites |
| --- | ---: | ---: |
| `simd_eq` | 15 | 47 |
| `simd_shuffle` | 10 | 44 |
| `simd_splat` | 9 | 40 |
| `simd_bitmask` | 9 | 40 |
| `simd_or` | 9 | 20 |
| `simd_reduce_all` | 9 | 20 |
| `simd_extract` | 6 | 7 |
| `simd_ge`, `simd_lt` | 6 | 12 |
| `simd_shr`, `simd_shl`, `simd_add` | 2 | 9 |
| `simd_cast` | 1 | 1 |
| `llvm.aarch64.neon.umaxp.v16i8`, `llvm.aarch64.neon.tbl1.v16i8` | 1 | 2 |
| an integer of 128 bits (a niche tag) | 1 | 4 |

Most of the sites are the standard library's own: `core::str::pattern::simd_contains` and the masks of `core::simd`
it uses, instantiated in every crate that searches a string, and the NEON code of `memchr` and `hashbrown`.

## Code generation

`zrust-codegen --threads 1` over the ZRMIR of every unit of the build (`ZRUST_KEEP_ZRMIR=1`, 1034 files in 273
crates), one process per crate as in the build, two rounds, `/usr/bin/time -l`:

| | CPU, s | Instructions | Peak RSS | Object files |
| --- | ---: | ---: | ---: | ---: |
| T25, round 1 | 12.27 | 221,551,218,184 | 176.2 MB | 284,806,072 |
| T25, round 2 | 12.23 | 221,012,948,368 | 176.2 MB | 284,806,072 |
| T33, round 1 | 10.80 | 204,407,835,327 | 176.2 MB | 283,237,224 |
| T33, round 2 | 10.84 | 204,511,304,088 | 176.2 MB | 283,237,224 |

The 22 units one by one (best wall time of three, instructions of the last run):

| Unit | T25 (LLVM), s | T33 (zjit), s | Instructions |
| --- | ---: | ---: | --- |
| tokio, unit 14 | 0.14 | 0.02 | 1.72e9 → 4.00e8 |
| tokio, unit 07 | 0.12 | 0.02 | 1.60e9 → 3.80e8 |
| memchr | 0.11 | 0.01 | 1.36e9 → 2.33e8 |
| proptest, unit 06 | 0.10 | 0.02 | 1.37e9 → 2.94e8 |
| rusty_fork | 0.10 | 0.01 | 1.09e9 → 2.42e8 |
| the other 17 | 1.20 | 0.20 | 6.0e8 … 1.2e9 → 1.3e8 … 2.8e8 each |
| all 22 | 1.77 | 0.28 | |

## The size of the code

`__TEXT` of the 22 object files that differ (`size`): 1,485,945 bytes from LLVM, 1,871,971 from zjit. By function
(`nm -n`, functions present in both):

| | LLVM | zjit |
| --- | ---: | ---: |
| Functions of `core::simd`, `core::arch` and the SIMD code of `core::str` | 109,104 | 115,184 |
| All other functions | 1,023,636 | 1,480,736 |

A first version that handled every lane apart and found the address of the vector again for each lane made the SIMD
functions several times larger (`Mask::<i8, 64>::valid` was 15,968 bytes where LLVM's is 368) and the 22 files
2,145,731 bytes. Equality, the bitwise operations, `simd_splat`, `simd_bitmask`, the reductions and the runs of a
`simd_shuffle` now take a register of lanes at a time, and the address is found once per vector.

## The clean build

Six builds of each, alternating (three pairs in each order):

| | Wall, s | CPU, s | Target directory |
| --- | --- | --- | ---: |
| T25 | 17.43 16.64 15.78 16.55 16.96 17.16 | 115.09 115.93 119.24 119.91 118.01 120.10 | 1,096,875,084 |
| T33 | 17.51 17.57 19.17 19.86 16.98 18.80 | 112.46 117.03 115.83 120.54 115.44 118.76 | 1,098,997,549 |
| median, T25 | 16.80 | 118.63 | |
| median, T33 | 18.19 | 116.43 | |

By kind of file (MB): T25 has 657.8 without a suffix (executables), 263.5 `.o`, 98.7 `.rlib`; T33 has 663.1, 261.8
and 97.3.

**Why the wall time says nothing here.** The last unit to finish decides it, and that is the test build of tokio's
library, the longest unit of the build. Cargo starts the 190 test units in an order that changes from run to run
(`cargo --timings`): in two builds with the same T33 binaries from another path that unit was the 174th to start in
one and the 86th in the other, and the builds took 22.4 and 16.9 s. The unit itself takes 5.1 s on T25 and 3.8 to
4.0 s on T33 when it starts late, and the durations of all test units add up to 153.0 s on T25 and 146.3 s on T33
in the pair measured that way.

## tokio's tests

`cargo test -p tokio --features full --lib --tests --no-fail-fast -- --skip fifo_multiple_writes` built by T33:
1606 passed, 0 failed, in 190 executables.

`fifo_multiple_writes` (`tests/net_unix_pipe.rs`) is left out because it hangs on this machine whatever builds it:
in ten runs of the test executable it hung twice built by stock rustc, five times built by T25 and four times built
by T33.

## Commands

```sh
# units per code generator
ZRUST_ZJIT_VERBOSE=1 RUSTC=<zig-out>/bin/zrust-rustc CARGO_INCREMENTAL=0 CARGO_TARGET_DIR=<new> \
    rustup run 1.100.0 cargo test -p tokio --features full --lib --tests --no-run 2> build.log
grep -c 'rcgu.zrmir: zjit$' build.log; grep -c 'rcgu.zrmir: LLVM' build.log

# code generation alone, per crate directory of a build made with ZRUST_KEEP_ZRMIR=1
/usr/bin/time -l <zig-out>/bin/zrust-codegen --threads 1 --helpers h.o --in <unit>.zrmir... --out <unit>.o...
```
