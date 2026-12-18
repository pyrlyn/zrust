---
title: "T27: what stays on LLVM, and bitreverse on zjit"
tags:
  - zrust
  - research
---

# T27: what stays on LLVM, and `bitreverse` on zjit

Part of pyrlyn/zrust#55. A fresh count of the units zjit refuses, compared with what the native backend pull request
(#52) already changes, and one gap it does not touch closed: the intrinsic `bitreverse` (`reverse_bits`) of integers
up to 64 bits. The raw data is in [`data/t27/`](data/t27/).

## Setup

| | |
| --- | --- |
| Host | Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1; shared with other jobs (load average given with each run) |
| rustc | `rustc 1.102.0-nightly (20fe935d5 2026-11-23)`, the pinned `nightly-2026-11-24`; Cargo 1.100.0 for tokio |
| zjit | `pyrlyn/zjit` v0.4.0, `e47aa8939e46e3b160226f9c00c4cfc8d0fdd282` (unchanged) |
| Before | `main` at `688bacca2d4666fd0ed7ca20bf619b5194988581`, built clean |
| After | the same with this pull request |
| tokio | `0dfdc6ac20029a0c0271626379504318d4f1c7f2` (the commit of [`BENCH_TOKIO.md`](../BENCH_TOKIO.md)); `Cargo.lock` made by `cargo generate-lockfile`, SHA-256 `1d9f162cf2bec10748f1a6f51ea29eee9e8afc470be19a45ac34968f0d18387f` |

## What stays on LLVM in tokio's test build

`cargo test -p tokio --features full --lib --tests --no-run` from an empty target directory with
`ZRUST_ZJIT_VERBOSE=2`, counted by `scripts/zjit_coverage.py`
([`tokio-coverage-main.txt`](data/t27/tokio-coverage-main.txt)): 1,031 units, 932 on zjit, 99 on LLVM (90.4%);
16.9 s wall, 82.3 s user, peak RSS of one process 659 MiB, load average 8.5 to 11.9.

| Units | Freed alone | Reason | In #52 |
| ---: | ---: | --- | --- |
| 35 | 12 | NEON vectors passed directly (`uint8x16_t`, `uint32x4_t`, `hashbrown`'s `Group`: memchr, chacha20, hashbrown) | vector ABI |
| 30 | 29 | the LLVM intrinsic `llvm.aarch64.isb` (`spin_loop`) | yes |
| 18 | 12 | C-variadic functions | Darwin fixed variadic calls |
| 17 | 0 | `simd_*` intrinsics | yes, in part |
| 11 | 4 | 128-bit integers in pairs and enums (`Option<u128>`, `core::num` parsing) | wide pairs, wide tags |
| 5 | 5 | Apple AArch64 narrow integers on the stack | packed stack arguments |
| 5 | 2 | `bswap` | yes |
| 5 | 5 | statics the linker must keep (`#[used]`) | yes |
| 2 | 2 | `ptr_mask` | yes |
| 1 | 0 | `ctpop` of a 128-bit integer | yes |

Every reason tokio still has is one #52 changes, so a slice for this issue that does not collide with it has to come
from elsewhere. The generated programs of `scripts/difftest.py` (#58) give one: in seed 3 (400 programs), 49 units
went to LLVM first for `bitreverse`, which #52 does not touch.

## `bitreverse` on zjit

zjit has no bit-reverse instruction, so the reversal is built from what it has: the value, masked to the width of
its type, has neighbouring fields of 1, 2, 4, ... bits swapped up to half the width (`bitReverse` in
`src/codegen/zjit/body.zig`). That reverses each aligned field of the type's width, and the value's is the low one.
A 128-bit integer stays a refusal, now named as one (`the intrinsic `bitreverse` of a 128-bit integer`).

`tests/run-pass/bit_reverse.rs` (`zjit: strict`) checks 8, 16, 32 and 64 bits, signed and unsigned, `usize` and
`isize`, at the edges; its expected output was written from an independent reference (Python reversing the binary
digits), and stock rustc, zjit, zjit with `-g` and LLVM `-O2` print it.

### Generated programs

Seed 3, programs 0 to 399, `--jobs 8 --verify 1`, configurations `zjit-O0`, `auto-O0`, `llvm-O0`; load average 6 to
15 ([`difftest-seed3-before.tsv`](data/t27/difftest-seed3-before.tsv), [`-after.tsv`](data/t27/difftest-seed3-after.tsv)):

| | Before | After |
| --- | ---: | ---: |
| `zjit-O0` match / refused | 90 / 310 | 95 / 305 |
| `auto-O0` units on zjit / LLVM | 638 / 535 | 649 / 524 |
| units with `bitreverse` among their fallback reasons | 49 | 1 (`u128`) |
| mismatches | 0 | 0 |

Both runs also have 8 `auto-O0` errors: 128-bit `saturating_add`/`saturating_sub` blamed on the ZRMIR, the bug #57
fixes, which `main` still has. Most units that had `bitreverse` have another refusal too, so 11 of the 49 moved.

### Compile, size, run time

The fixture compiled 15 times by each build, interleaved, default `auto`, no `ZRUST_*` variable set
([`compile-bit_reverse.json`](data/t27/compile-bit_reverse.json), script [`measure.py`](data/t27/measure.py)),
load average 7.6 to 8.0:

| | Wall, median (range) | CPU, median | Peak RSS | Executable |
| --- | ---: | ---: | ---: | ---: |
| Before (one unit on LLVM) | 0.177 s (0.163 to 0.214) | 0.242 s | 100.2 MiB | 494,888 bytes |
| After (all on zjit) | 0.151 s (0.137 to 0.197) | 0.218 s | 100.2 MiB | 495,768 bytes |

The compile is shorter because no unit needs LLVM, which is loaded only on first need. The executable is 880 bytes
larger: LLVM's unoptimized code uses AArch64's `rbit`, zjit's uses about 30 instructions.

Run time of a loop of 20,000,000 calls of a function that reverses a `u64`, `u32`, `u16` and `u8`
([`run-reverse_bits.rs`](data/t27/run-reverse_bits.rs), [`run-reverse_bits.json`](data/t27/run-reverse_bits.json)),
7 interleaved runs, medians: stock rustc unoptimized 0.116 s, before 0.537 s, after 0.695 s. All three print the same
sum. Unoptimized code that reverses bits in a hot loop is 29% slower on zjit than with this one unit on LLVM; a
bit-reverse instruction in zjit would remove that, and would be a change to pyrlyn/zjit with its own pin.

### tokio

The same build after the change: 1,031 units, 932 on zjit, unchanged ([`tokio-coverage-after.txt`](data/t27/tokio-coverage-after.txt)),
as tokio and its dependencies reverse no bits; 13.0 s wall, 82.4 s user, peak RSS of one process 626 MiB.
`cargo test` of that build (`--no-fail-fast`, same target directory, nothing rebuilt): 190 test binaries, 1,607
tests passed, none failed.

## Reproduce

```sh
mise run build
cargo +1.100.0 test -p tokio --features full --lib --tests --no-run   # in tokio, with:
#   RUSTC=<zrust>/zig-out/bin/zrust-rustc ZRUST_ZJIT_VERBOSE=2 CARGO_TARGET_DIR=<new dir>, output saved to build.log
scripts/zjit_coverage.py < build.log
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --verify 1 --configs zjit-O0,auto-O0,llvm-O0 --json after.json  # with #58
python3 docs/perf/data/t27/measure.py 15   # builds main at 688bacc in a temporary directory, then 15 runs each
```
