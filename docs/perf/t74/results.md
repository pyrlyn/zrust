---
title: "T74. Cold start of rust-analyzer: Forge v0.2.4 versus ZRust"
tags:
  - zrust
  - research
---

# T74. Cold start of rust-analyzer: Forge v0.2.4 versus ZRust

Same-host run of the [cold-start suite](../cold-start.md) for ZRust (`jit`),
[Forge v0.2.4](https://github.com/0xtlt/forge/releases/tag/v0.2.4)
(`8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9`, published 2026-12-25), stock nightly LLVM
and stock stable LLVM. The column to compare is `total`: from the start of Cargo to the
checked document-symbol response. Times are seconds. Median of 10 rotating rounds; p95
is the nearest rank. Never cherry-picked. Compiler behaviour was not changed.

The default `sources` scenario only: a fresh copy of rust-analyzer with an empty target
and downloaded dependency sources. Prepared-set scenarios (`external`, `crates`, `hir-ty`,
`hir-ty-line`, `dependency`, `ready`) are ZRust-only and were not run.

T73 measured clean Cargo fixtures on Linux x86-64 and explicitly did not re-run this
suite. Those times are not this result.

## Host

Apple M5 Pro (Virtual), 6 cores, 10 GiB, macOS 26.6.2 (`Darwin arm64`). The documented
Apple Silicon procedure is an M3 Max, 16 cores, 64 GiB, macOS 27.0.1, `cargo -j16`,
20 rounds. This run used `-j4` and 10 rounds so the 10 GiB machine could finish a
four-tool rotation. Forge was invoked with `--no-store`, `FORGE_POWER=max` and
`FORGE_SCHEDULER=0`: on six cores Forge's default `auto` power would leave up to four
cores free. That is a host adaptation, not the documented M3 Max command.

| Tool | Version |
| --- | --- |
| ZRust | built from `a8a11bb` (main, includes T73), `zjit-debug` through `zrust cargo` |
| rustc nightly (ZRust and `nightly`) | 1.102.0-nightly `20fe935d5` 2026-11-23, LLVM 23.1.6 |
| rustc stable (Forge and `stable`) | 1.101.0 `4fe83d837` 2026-12-22, LLVM 23.1.8 |
| Forge | v0.2.4, git `8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9`, `bin/forge` sha256 `6fc149f6…`, `librustc_codegen_forge.dylib` sha256 `1952a53c…` |
| rust-analyzer | `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` |
| Zig | 0.17.1 |

Reproduce:

```sh
export CARGO_HOME=/absolute/path/to/private-cargo-home
cargo +nightly-2026-11-24 fetch --locked --target aarch64-apple-darwin --manifest-path "$RA/Cargo.toml"
mise run bench-cold -- --checkout "$RA" --prefix "$PWD/zig-out" \
  --forge /path/to/forge-v0.2.4 --out "$NEW_DIR" --rounds 10 --jobs 4 \
  --scenarios sources --keep-timings
```

Frontends differ (`nightly-2026-11-24` vs `1.101.0`). Rank each tool against its own
stock LLVM as well as against each other. The user's question is the same-host
cold-start comparison; that ranking is reported below and is cross-frontend.

## Totals

Seconds, p50 / p95, [cold.csv](cold.csv), [summary.json](summary.json). `jit` is ZRust.

| Tool | build | init | request | **total** |
| --- | ---: | ---: | ---: | ---: |
| nightly | 44.926 / 47.719 | 3.707 / 4.062 | 0.007 / 0.009 | 48.588 / 51.399 |
| **ZRust** | 31.297 / 35.630 | 0.292 / 0.491 | 0.002 / 0.003 | **31.614** / 35.942 |
| Forge | 32.767 / 33.497 | 2.974 / 3.309 | 0.008 / 0.014 | 35.934 / 36.493 |
| stable | 38.995 / 42.417 | 3.751 / 4.052 | 0.007 / 0.008 | 42.821 / 46.320 |

**ZRust is faster than Forge on `total`:** 31.614 s vs 35.934 s at the median, 4.320 s
(12% of Forge's median). Faster in 8 of 10 paired rounds. Against its own nightly,
ZRust is 16.974 s faster. Forge against its own stable is 6.887 s faster.

Forge's `total` p95 is tight (36.493). ZRust's p95 (35.942) is still below Forge's
median.

Wrapper `rustc` counts are 239 (nightly, stable) and 240 (ZRust). Forge is 0: it
replaces `RUSTC_WRAPPER`, so those columns are not a compilation count. Cargo printed
`Compiling` 213 times in every Forge log, matching the other tools. No
`forge: warning:` line in any of the ten timed Forge logs. Absence of warnings is not
a proof that every unit used Forge's backend (see [T73](../t73/results.md)).

## Why ZRust's total is smaller

The suite splits `total` into `build` (Cargo), `init` (server launch through initialize)
and `request` (open + document symbol). Those three, plus a small editor overhead, are
the whole of `total`. Measured from the ten timed rows:

| Part | ZRust p50 | Forge p50 | Forge minus ZRust | Share of the 4.320 s total gap |
| --- | ---: | ---: | ---: | ---: |
| `build` | 31.297 | 32.767 | +1.470 | 34% |
| `init` | 0.292 | 2.974 | +2.682 | 62% |
| `request` | 0.002 | 0.008 | +0.006 | ~0% |
| rest of `total` (Vim) | 0.023 | 0.185 | +0.162 | 4% |

**The gap is mostly server launch, not the compile.** Forge's initialize is in the
same 3–4 s band as nightly (3.707) and stable (3.751). ZRust's is 0.292 s. That 2.7 s
is larger than the 1.5 s median build difference.

Paired builds do not all go the same way: Forge's `build` is faster in 5 of 10 rounds,
and the median of (Forge build − ZRust build) is −0.543 s. Independent medians still
favour ZRust's build by 1.470 s because ZRust's slow rounds pull its median less than
they pull a paired delta. Either reading: the compile is close; the launch is not.

Inference, not measured in this run: ZRust's `init` is the native JIT launcher
(`zrust-jit-ld`), which loads objects in process, while Forge and stock rustc emit a
conventional linked `rust-analyzer`. [T52](../t52/results.md) and [T72](../t72/results.md)
describe that launcher. This run did not time dyld versus in-memory link as a separate
experiment; `init` is the evidence.

`request` is 2–14 ms for every tool. The first checked symbol is not where the tools
differ.

## Compiler calls and backend work

From the timed ZRust rows: 240 live rustc logs, 6297 regular CGUs, 0 reused, 6335
native units, every `llvm_*` counter 0. The LLVM inside stock rustc still builds
proc macros and build scripts, and is not counted by those columns.

Forge and stock have zeros in the ZRust audit columns because they are not ZRust.
They are not evidence about Forge's backend mix.

## Extra timings and phases (not among the rows)

`--keep-timings` kept one more `sources` build per mode with Cargo `--timings`, and
`-Ztime-passes` for nightly and ZRust only (stable rustc has no `-Ztime-passes`).
Those wall times are not comparable with the rows. They show where work sits.

Critical path, last crates, from that extra build:

| Tool | hir-def | hir-ty | rust-analyzer lib | rust-analyzer bin |
| --- | ---: | ---: | ---: | ---: |
| nightly | 10.21 | 14.65 | 5.09 | 0.82 |
| ZRust | 7.30 | 12.09 | 3.53 | 0.33 |
| Forge | 4.93 | 7.65 | 3.01 | 0.98 |
| stable | 11.24 | 14.95 | 5.65 | 1.09 |

Cargo's recorded codegen section on `hir-ty` in that extra build: Forge 1.38 s, ZRust
6.51 s, nightly 6.58 s, stable 6.12 s. Frontend on the same unit: Forge 6.27 s, ZRust
5.58 s, nightly 8.07 s, stable 8.83 s. **Inference from this extra build, not from the
timed rows:** Forge's backend is cheaper on the long workspace crates, which matches
Forge's tighter build p95 (33.497 vs ZRust 35.630) and the rounds where Forge's build
wins. It does not reverse the `total` ranking, because `init` still dominates the gap.

`-Ztime-passes` sums over parallel rustc processes, so they are longer than the wall
time. Workspace crates, one instrumented build:

| Pass | nightly | ZRust |
| --- | ---: | ---: |
| analysis | 17.701 | 21.079 |
| codegen | 29.766 | 15.468 |
| collection (`mono`) | 11.860 | 19.138 |
| expand | 1.792 | 1.926 |

ZRust's summed workspace codegen is about half of nightly's. Collection is longer,
as in T52: it now runs beside crates above. Forge has no row here.

`--bound` and `--workspace` were not passed. No charts: this suite does not use
benchcharts. zbmk is not the harness for this comparison.

## Files

| File | What |
| --- | --- |
| [host-pre.txt](host-pre.txt) | `uname`, CPU, memory, rustc `-vV` before the first series |
| [host.json](host.json) | command, jobs, rounds, tool versions, Forge manifest |
| [cold.csv](cold.csv) | 40 timed rows |
| [summary.json](summary.json) | suite medians and p95 |
| [phases.csv](phases.csv) | `-Ztime-passes` for nightly and ZRust |
| [units.csv](units.csv) | Cargo `--timings` units of the extra build |
| [timings/](timings/) | raw `UNIT_DATA` and critical edges per mode |
