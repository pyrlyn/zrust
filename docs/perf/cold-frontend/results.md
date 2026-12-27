---
title: "Cold debug rust-analyzer: deferred MIR checking and incremental auto"
tags:
  - zrust
  - research
---

# Cold debug rust-analyzer: deferred MIR checking and incremental auto

Same-host run of the [cold-start suite](../cold-start.md) `sources` scenario, 10 rotating
rounds, `cargo -j4`. `current` is unmodified main (`32c0e1d`). `jit` is this change, built
from the same tree. Times are seconds. Median of 10; p95 is the suite's nearest rank.
Never cherry-picked. The T74 jit timeline (31.53 s) and ZRust build median (31.297 s)
were measured on Apple M5 Pro (Virtual). **This host is Apple M4 Pro (Virtual).** Those
T74 numbers are not a comparison.

## Host

Apple M4 Pro (Virtual), 6 cores, 10 GiB, macOS 26.6.2 (`Darwin arm64`). rust-analyzer
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`. rustc 1.102.0-nightly `20fe935d5` 2026-11-23.
Command in [host.json](host.json). Paths under `/Users/lume/zrust-bench`. The built
`rust-analyzer` answered the cold-start document-symbol check in every timed round
(4 probes, 0 rejected).

## What changed

The shim cannot skip rustc typeck. The Cargo frontend of a library ends when `rmeta` is
written. For a strict-debug rlib, the body loop (`MIR_checking`) ran before that write
and sat on the chain of frontends. It now runs at the start of `codegen_crate`
([ZJIT.md](../../ZJIT.md#bodies-checked-after-the-metadata)). Typeck is unchanged.
`ZRUST_MIR_CHECK_AFTER_METADATA=0` restores rustc's own order.

`zrust cargo` now defaults `ZRUST_INCREMENTAL=auto` so a crate compiled for the first
time does not take an incremental session. Incremental on a cold compile occupies a
Cargo `-j` slot for longer and records many CGUs that are not reused. `prepare` and a
build that installs a prepared set still use `always`. An explicit `ZRUST_INCREMENTAL`
is left alone. The cold `--jobs-frontend` default is `min(8, CPUs)`.

The bench harness no longer forces `ZRUST_INCREMENTAL=always`, so the cargo default
applies.

## Totals

Seconds, p50 / p95, [cold.csv](cold.csv), [summary.json](summary.json).

| Tool | build | **total** |
| --- | ---: | ---: |
| nightly | 47.900 / 66.280 | 52.456 / 71.121 |
| main (`current`) | 36.518 / 52.161 | 36.926 / 52.893 |
| this change (`jit`) | **32.003** / 45.375 | **32.378** / 45.993 |

Median `total` on this host: 36.926 s → 32.378 s (−4.548 s, 12% of main). Wrapper
`rustc` counts are 240 for both ZRust modes. CGUs on the timed rows: main 6335 native
(0 reused), this change 909 native (0 reused). Incremental auto on a first compile is
the occupancy change; deferred MIR checking is the frontend change.

## Extra timings (not among the rows)

`--keep-timings` kept one more `sources` build per mode. Those wall times are not the
medians.

Cargo frontend of the T74 critical-path crates, extra build ([units.csv](units.csv)):

| Crate | main frontend | this change | main duration | this change duration |
| --- | ---: | ---: | ---: | ---: |
| hir-def | 3.39 | **2.27** | 7.84 | 6.71 |
| hir-ty | 5.16 | **4.72** | 11.62 | 14.14 |
| ide-assists | 2.30 | **1.45** | 5.05 | 4.00 |

Start delays along the recorded critical path (sum of `scheduler_slack_s` in
[critical-edges.json](timings/jit/critical-edges.json)):

| | main | this change |
| --- | ---: | ---: |
| Sum of start delays | 9.28 | 11.50 |
| syn → derive-where | 6.09 | 5.81 |

`-Ztime-passes` sums over parallel rustc processes ([phases.csv](phases.csv)).
Workspace crates, extra build: analysis 19.884 s → 14.728 s; metadata 0.603 s → 3.404 s.
Third-party crates: analysis 18.771 s → 12.887 s; metadata 1.726 s → 8.762 s. The body
loop moved after `generate_crate_metadata`, so rustc counts it under metadata.

## What did not improve

- **Start-delay sum on the extra build.** syn → derive-where shrank slightly (6.09 s →
  5.81 s). Later slacks grew (`hir` → `ide-db` 1.62 s → 3.67 s; `ide-db` → `ide-assists`
  0.05 s → 1.53 s). Cargo `-j4` still holds a slot until rustc exits; moving
  `MIR_checking` after `rmeta` does not free the slot.
- **hir-ty full unit duration on the extra build** (11.62 s → 14.14 s). Its Cargo
  codegen section was 6.46 s → 9.42 s. That is one instrumented build, not the median
  of ten. The median build still fell.
- **Typeck.** rustc still type-checks the crate before metadata.
- **Crates with `#[expect]`.** Added after these measurements: such a crate keeps rustc's own order
  ([ZJIT.md](../../ZJIT.md#bodies-checked-after-the-metadata)), so it gains nothing from the deferral.

## Files

| File | What |
| --- | --- |
| [host.json](host.json) | command, jobs, rounds, CPU, versions |
| [cold.csv](cold.csv) | 30 timed rows |
| [summary.json](summary.json) | suite medians and p95 |
| [phases.csv](phases.csv) | `-Ztime-passes` of the extra build |
| [units.csv](units.csv) | Cargo `--timings` units of the extra build |
| [timings/](timings/) | `UNIT_DATA` and critical edges per mode |
