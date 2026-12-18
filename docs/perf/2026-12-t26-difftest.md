---
title: "T26: generated-program differential tests, first runs"
tags:
  - zrust
  - research
---

# T26: generated-program differential tests, first runs

What `scripts/difftest.py` ([`DIFFTEST.md`](../DIFFTEST.md)) found and what it costs, on one machine. The raw data is in
[`data/t26/`](data/t26/): the full reports of the two timed runs (`m40_*.json`, program output left out) and one line
per program of the two larger runs (`hunt*.tsv`: features, result of every configuration, units on zjit and on LLVM).

## Setup

| | |
| --- | --- |
| Host | Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1; shared with other jobs (load average 12 to 28 during the runs, given with each run) |
| rustc | `rustc 1.102.0-nightly (20fe935d5 2026-11-23)`, LLVM 23.1.6: the pinned `nightly-2026-11-24` |
| zjit | `pyrlyn/zjit` v0.4.0, `e47aa8939e46e3b160226f9c00c4cfc8d0fdd282` |
| zrust | `main` at `688bacc` with this pull request and the two fixes it led to (`const_index_out_of_bounds`, 128-bit saturating refusal) applied locally |
| Flags | `--edition 2021 -C overflow-checks=on -C debug-assertions=on --cap-lints allow`, `ZRUST_VERIFY_IR=each` unless said otherwise |

## Bugs

| Program | Configurations | Result before | Bug | Fixed in |
| --- | --- | --- | --- | --- |
| `1:2` (generator before `bit_intrinsics` became a feature) | `llvm-O2`; `zjit-O0-mir2` on the reduced program | `error`: `the ZRMIR is inconsistent: element 18446744073709551613 of an array of 2` | rustc's MIR optimizer makes `a[(-3isize) as usize]` a constant-index projection behind the bounds check that always panics; both code generators rejected the projection | its own pull request, fixture `tests/run-pass/const_index_out_of_bounds.rs` |
| `2:143` | `zjit-O0`, `zjit-O0-g`, `zjit-O0-mir2`; hidden in `auto-O0` by the fallback | `error`: `core::num::<i128>::saturating_sub`: `the ZRMIR is inconsistent: a value that is not a scalar where one belongs` | zjit's inline saturating arithmetic read a 128-bit operand as a scalar instead of refusing it | its own pull request, test `tests/zjit-refusals/wide_saturating.rs` |

Both were found by runs of 20 and 300 programs, before the fixes. After them:

| Run | Load average | Programs | Invalid | `zjit-O0` | `zjit-O0-g` | `zjit-O0-mir2` | `auto-O0` (units zjit / LLVM) | `llvm-O0` | `llvm-O2` | Time, 8 jobs |
| --- | --- | ---: | ---: | --- | --- | --- | --- | --- | --- | ---: |
| seed 2, 0..299 | 15 to 19 | 300 | 0 | 56 match, 244 refused | 56, 244 | 57, 243 | 300 match (450 / 415) | 300 match | 300 match | 168 s |
| seed 3, 0..399 | 15 to 19 | 400 | 0 | 90 match, 310 refused | 90, 310 | 90, 310 | 400 match (638 / 535) | 400 match | 400 match | 233 s |

No mismatches: in 700 programs no code generator printed anything stock rustc did not. Stock rustc compiled all of
them and its unoptimized and optimized builds agreed on all of them, so the generator made no invalid program.

## Why units stay on LLVM

The first refusal of each of the 535 units `auto-O0` gave LLVM in seed 3 (a unit can have more reasons; this is what
`ZRUST_ZJIT_VERBOSE=1` reports):

| Units | Programs | Reason |
| ---: | ---: | --- |
| 168 | 128 | passing an integer narrower than 64 bits on the stack (Apple's AArch64 packs it) |
| 127 | 94 | an integer of 128 bits (`Option<i128>`, closures and `core::num` functions on 128-bit integers) |
| 100 | 69 | passing a `std::simd` vector directly |
| 49 | 44 | the intrinsic `bitreverse` |
| 44 | 38 | the intrinsic `bswap` |
| 32 | 31 | `ctpop`, `ctlz`, `cttz`, `saturating_add`, `saturating_sub` of a 128-bit integer |
| 11 | 11 | passing a 128-bit integer on the stack |
| 4 | 4 | passing a struct in registers of mixed kinds |

These are what the native coverage work (pyrlyn/zrust#55, #52) can take on next, measured on programs nobody chose.

## Cost

Seed 1, programs 0 to 39, one job at a time (`--jobs 1`), so that the times are of one compilation each. Medians over
the programs the configuration compiled (zjit compiled 8 of the 40 alone). Compile times are of the whole `rustc`
or `zrust rustc` process; peak RSS is what `wait4` reports for it. Run times are of the generated program and mostly
measure the machine's load.

`ZRUST_VERIFY_IR=each` (load average 27.9 at the start, 12.9 at the end, 138 s in all):

| Configuration | Compiled | Wall, median | CPU, median | Peak RSS, median | Peak RSS, max |
| --- | ---: | ---: | ---: | ---: | ---: |
| `stock-O0` | 40 | 0.221 s | 0.298 s | 122.6 MiB | 131.3 MiB |
| `stock-O2` | 40 | 0.292 s | 0.386 s | 124.1 MiB | 132.6 MiB |
| `zjit-O0` | 8 | 0.235 s | 0.290 s | 123.6 MiB | 127.1 MiB |
| `zjit-O0-g` | 8 | 0.479 s | 0.538 s | 124.3 MiB | 128.0 MiB |
| `zjit-O0-mir2` | 8 | 0.225 s | 0.286 s | 123.7 MiB | 126.0 MiB |
| `auto-O0` | 40 | 0.277 s | 0.372 s | 124.5 MiB | 128.0 MiB |
| `llvm-O0` | 40 | 0.277 s | 0.380 s | 124.3 MiB | 128.1 MiB |
| `llvm-O2` | 40 | 0.706 s | 0.979 s | 125.2 MiB | 129.0 MiB |

`ZRUST_VERIFY_IR=1` (load average 12.9 at the start, 11.9 at the end, 95 s in all): `llvm-O2` 0.324 s wall and 0.440 s
CPU, `llvm-O0` 0.269 s and 0.368 s, `auto-O0` 0.265 s and 0.357 s; the zjit and stock configurations within 0.03 s of
the run above. Verifying after every pass makes an `llvm-O2` compilation of these programs 2.2 times as long; the
unoptimized pipeline has few passes and costs about 3%. The 8 programs zjit compiled alone are not the same set as
the 40 the others compiled, so their times are not comparable with the others'.

The `-g` builds take twice as long because rustc runs `dsymutil` after the link on macOS.

In CI (`mise run smoke`): 12 programs, 4 jobs, every configuration: 8.9 s on this machine at a load average of 8.

## Reproduce

```sh
mise run build
python3 scripts/difftest.py --seed 2 --count 300 --jobs 8 --json hunt2.json
python3 scripts/difftest.py --seed 3 --count 400 --jobs 8 --json hunt3.json
python3 scripts/difftest.py --seed 1 --count 40 --jobs 1 --verify each --json m40_each.json
python3 scripts/difftest.py --seed 1 --count 40 --jobs 1 --verify 1 --json m40_v1.json
python3 scripts/difftest.py --program 2:143 --configs zjit-O0 --keep /tmp/p2143   # the second bug, before its fix
```
