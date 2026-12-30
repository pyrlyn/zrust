---
title: "T40: the wait for zrust-codegen, and a second checkout"
tags:
  - zrust
  - research
---

# T40: the wait for zrust-codegen, and a second checkout

The last two measurements of T40, on rust-analyzer `ab4c80c` (debug, `zrust cargo build`, strict `zjit-debug`, the
harness of `scripts/bench_lsp.py`), with ZRust of pull request #185 built with `-Doptimize=ReleaseFast`. Apple M3 Max,
16 cores, 64 GB, macOS 27.0.1, shared with other sessions' builds: the load average was 25 to 75, so the seconds are
those of a busy machine. The conclusions rest on differences far larger, or bounds far smaller, than that noise.

## The wait inside `codegen_crate` (T40.2)

`codegen_crate` returns only when `zrust-codegen` has written its objects. rustc's own LLVM backend returns earlier,
and rustc serializes the dependency graph meanwhile. A probe in the shim timed, for every crate, the wait for
`zrust-codegen` to end and the time from the return of `codegen_crate` to `join_codegen`, which is all the work the
wait could overlap. The gain of moving the wait is at most the smaller of the two.

| Build | Cargo, s | Crates | Wait, sum | Upper bound of the gain, sum |
| --- | ---: | ---: | ---: | ---: |
| Clean | 27.59 | 240 | 3,915 ms | 927 ms |
| Body edit, 8 rounds | 3.79 to 7.86 | 2 | 7 to 13 ms | 7 to 12 ms |

The sums of the clean build are over crates Cargo compiles in parallel; the largest single one is `hir_ty` with 71 ms,
then `hir_def` with 45 ms and `rust_analyzer` with 44 ms. A body edit, which T40 is about, could win 0.2 to 0.3 %.

**Not removed.** The reports of `zrust-codegen` hold placeholders of type names that `deferred_names::resolve` fills in,
and it needs `tcx`, which is gone in `join_codegen`; every build would have to print those names ahead of time,
about a quarter of what encoding a unit cost ([ZRMIR.md](../../ZRMIR.md), "Type names"). A third of a percent of an edit does not pay for that.

Raw data: `codegen-wait-raw.csv` (build, crate, wait, time until `join_codegen`; a body edit compiles the library and
the program, both named `rust_analyzer`).

## A second checkout

The same sources in a second directory, built into an empty target directory: without a shared cache, and with
`ZRUST_OBJECT_CACHE` and `ZRUST_CRATE_CACHE` that a build of the first checkout has just filled. Five rounds, the
two builds alternating in order, the caches emptied before each round. Dependencies were fetched before.

| Build | Median, s | All rounds, s |
| --- | ---: | --- |
| First checkout, filling the caches | 32.45 | 30.09, 29.65, 54.84, 32.45, 86.33 |
| Second checkout, no cache | 21.87 | 23.52, 21.87, 20.82, 20.87, 55.87 |
| Second checkout, caches filled | 13.48 | 12.81, 32.54, 13.31, 13.48, 43.08 |

224 crates came from the crate cache in every round; of the units left, 146 came from the object cache and 3 were
compiled. The second checkout is 8.4 s (38 %) faster at the median, and faster in four rounds of five: in round 1
the cached build took 32.54 s against 21.87 s with the same hits as in the others, and why was not found out; round 4
ran at twice the load. Filling the caches costs the first build 10.6 s, more than one second checkout wins back: they
pay from the third checkout on, or for a target directory made anew more than once.

Raw data: `second-checkout-raw.csv`.
