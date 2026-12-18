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
never does. A merge of a crate's LLVM modules in `zrust-codegen` is worth building only with a workload that shows
calls across units surviving MIR inlining and costing time.

## Multi-crate differential tests

`zig build test` builds `tests/multi-crate` in six ways and checks that each prints what stock rustc's build
prints: stock rustc; zjit alone (`ZRUST_BACKEND=zjit`, both crates native); zrust `-O`; zrust `-O` with one codegen
unit; a zjit library linked into an LLVM program; an optimized LLVM library linked into a zjit program. The
program calls across the crate boundary a function it may inline and one it may not (`#[inline(never)]`), a
generic, reads a static of the library, calls its `#[no_mangle] extern "C"` function, and catches a panic of the
library with its own `catch_unwind`.

Not covered by this pull request: incremental edit and revert across crates (single-crate edit and revert is
`tests/run-pass/incremental_edit.rs`), debug-info coverage compared across these builds, and Tokio built with
`codegen-units = 1`.

## Reproduce

```sh
mise run build
zig build test --summary all 2>&1 | grep -E "multi-crate|lto"
python3 docs/perf/data/t28/measure.py 7   # 7 runs each; builds in a new temporary directory and writes cgu_bench.json there
```
