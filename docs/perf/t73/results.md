---
title: "T73. Forge v0.2.4 on Linux x86-64 versus ZRust"
tags:
  - zrust
  - research
---

# T73. Forge v0.2.4 on Linux x86-64 versus ZRust

Same-host run of ZRust (this repository at the commits named below), [Forge v0.2.4](https://github.com/0xtlt/forge/releases/tag/v0.2.4)
(`8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9`, published 2026-12-25), stock nightly LLVM and stock stable LLVM.
Harness: `scripts/bench_cargo.py`. Raw rows are next to this note. Times are milliseconds, median of the successful
runs (five for the first cli/workspace series, three for tokio and `--cross`). Never cherry-picked.

## Host

Linux x86_64, 4 × Intel Xeon, 16 GiB, GNU ld 2.42, 2026-12-26.

| Tool | Version |
| --- | --- |
| ZRust | `c26b881` for the baseline binaries; the crate-cache experiment is this change |
| rustc nightly (ZRust and `nightly`) | 1.102.0-nightly `20fe935d5` 2026-11-23, LLVM 23.1.6 |
| rustc stable (Forge and `stable`) | 1.101.0 `4fe83d837` 2026-12-22, LLVM 23.1.8 |
| Forge | v0.2.4, `bin/forge` sha256 `f982c547…`, `librustc_codegen_forge.so` sha256 `8d08c4d2…` |
| Zig | 0.17.1 |

Reproduce:

```sh
mise run bench-cargo -- --out "$HOME/zrust-bench/baseline" --tools nightly zrust forge stable --forge <v0.2.4> --check
mise run bench-cargo -- --out "$HOME/zrust-bench/tokio" --tools nightly zrust forge stable --forge <v0.2.4> --cases tokio --check --runs 3
mise run bench-cargo -- --out "$HOME/zrust-bench/cross" --tools zrust forge --forge <v0.2.4> --profiles debug --cases cli workspace --cross --runs 3
```

`--cross` sets `ZRUST_OBJECT_CACHE` and `ZRUST_CRATE_CACHE` for ZRust, and does not pass Forge `--no-store`.
Other series pass Forge `--no-store` so they compare backends, not stores.

The [zbmk tokio suite](../../benchmarks/ZBMK.md) has no Forge runtime, so the Forge comparison used `bench_cargo.py`
(including `--cases tokio`). That is the cargo-fixture probe (`tokio 1.48` with `rt`), not `cargo test -p tokio`.

## Hypotheses from the older T37 / v0.2.0 write-up

Checked on this host against v0.2.4. Medians.

| Claim | This run |
| --- | --- |
| Forge ahead on cold debug of small/medium fixtures (cli, workspace, tokio) | **Not on cli/workspace.** cli debug clean: ZRust 141 ms, Forge 196 ms, nightly 135 ms. workspace debug clean: ZRust 259, Forge 286, nightly 239. **Yes on tokio-rt:** Forge 833, ZRust 1114, nightly 950. |
| Forge ahead on release builds | **Yes on tokio release clean** (Forge 1167, ZRust 1993, nightly 1795) and on **release body edits**. cli/workspace release clean: ZRust and Forge are close; nightly/stable LLVM still win. |
| Forge ahead on second checkout / git worktree | **Yes, by a lot, until this change.** cli debug second: Forge 26 ms, ZRust 166 ms (object cache 0 hits). workspace: Forge 47, ZRust 276. |
| Forge ahead on disk and peak RSS | Mixed. workspace debug allocated: ZRust 7.0 MiB, Forge 16.6 MiB (Forge closer to stable). RSS is similar. |
| Forge ahead on warm release rebuilds | **Yes.** cli release body: Forge 94, ZRust 145, nightly 115. |
| Forge smaller binaries | Slightly, stripped. cli debug: nightly 346224, Forge 347600, ZRust 351528. tokio debug stripped: nightly 600616, Forge 602240, ZRust 1002816. |
| ZRust ahead or comparable on rust-analyzer cold debug | **Not re-run here** (needs ≥20 GiB free and the pinned checkout). |
| ZRust ahead on no-op vs Forge v0.2.0 defaults | **Yes vs v0.2.4 as well.** cli debug no-op: ZRust 10.4, Forge 13.3, nightly 10.4 (Forge wrapper). |
| ZRust ahead on JIT launch | **Not measured** (Linux x86-64, no Apple Silicon JIT). |

## Baseline table (cli / workspace, `--no-store` for Forge)

Median ms. [baseline.jsonl](baseline.jsonl), [baseline-summary.csv](baseline-summary.csv), [baseline-host.json](baseline-host.json).

| Case | Profile | Step | nightly | ZRust | Forge | stable |
| --- | --- | --- | ---: | ---: | ---: | ---: |
| cli | debug | clean | 135 | 141 | 196 | 137 |
| cli | debug | noop | 10.4 | 10.4 | 13.3 | 10.3 |
| cli | debug | body | 91 | 104 | 103 | 89 |
| cli | release | clean | 136 | 166 | 175 | 132 |
| cli | release | body | 115 | 145 | 94 | 110 |
| workspace | debug | clean | 239 | 259 | 286 | 246 |
| workspace | debug | body | 90 | 103 | 103 | 91 |
| workspace | release | clean | 210 | 267 | 244 | 201 |
| workspace | release | body | 116 | 145 | 91 | 112 |

Stripped cli debug: nightly 346224, ZRust 351528, Forge 347600, stable 347512 bytes.

## Tokio-rt fixture (`--cases tokio`)

[tokio.jsonl](tokio.jsonl), [tokio-summary.csv](tokio-summary.csv). Three runs. This is the cargo-fixture probe that depends on `tokio 1.48` with `rt`, not the full `cargo test -p tokio` zbmk suite.

| Profile | Step | nightly | ZRust | Forge | stable |
| --- | --- | ---: | ---: | ---: | ---: |
| debug | clean | 950 | 1114 | **833** | 1173 |
| debug | noop | 12.9 | 12.8 | 16.1 | 14.1 |
| debug | body | 106 | 121 | 118 | 129 |
| release | clean | 1795 | 1993 | **1167** | 1763 |
| release | body | 261 | 358 | **243** | 249 |

Forge's own backend, not LLVM, is why release clean and stripped size move. ZRust release still goes to LLVM (`ZRUST_BACKEND` auto / llvm). That gap is not a cache problem.

## Second checkout (`--cross`)

Empty second target, shared local store, copied sources. [cross.jsonl](cross.jsonl).

| Case | Tool | clean | second (before) | second (after crate cache) |
| --- | --- | ---: | ---: | ---: |
| cli debug | ZRust | 176 | 166 | **53** |
| cli debug | Forge | 327 | 26 | 25 |
| workspace debug | ZRust | 310 | 276 | **55** |
| workspace debug | Forge | 405 | 47 | 45 |

ZRust second checkout is 3.2× (cli) and 5.0× (workspace) faster than the object-cache-only baseline. It is **not** 30–40% faster than Forge: 53 vs 25 ms (cli, 2.1× slower) and 55 vs 45 ms (workspace, 1.22× slower). Cargo still starts a rustc process per unit; the crate cache only skips the compiler. Forge's store sits in the `forge` wrapper and restores more cheaply. A 30–40% win over Forge's 25 ms would be ~15–18 ms, next to a 10 ms no-op, and needs skipping Cargo itself (`FORGE_FAST_NOOP`), which this harness never invokes (`RUSTC=zrust-rustc`, not `zrust cargo`).

## What changed

Experiment, kept because `--cross` measured a real gain:

- **Workspace remapping** (`src/workspace_path.zig`): `--remap-path-prefix=<root>=.` and `-Zremap-cwd-prefix=.` when `ZRUST_CRATE_CACHE` or `ZRUST_OBJECT_CACHE` is set, or `ZRUST_RELOCATE_WORKSPACE=1`. Off for standalone `zrust rustc`. See [WORKSPACE_CACHE](../../WORKSPACE_CACHE.md).
- **Crate cache** (`src/crate_cache.zig`): `ZRUST_CRATE_CACHE=<dir>` stores rustc `link`/`obj` outputs under a BLAKE3 of remapped args and sources, and restores them in another checkout. Off when unset. `--cross` sets it.
- **`ZRUST_FRONTEND_JOBS`** applies on every host when set (was Apple Silicon `zrust cargo` only). Unset behaviour is unchanged. Not used in the timed series (4 cores, no measured win on these fixtures).

Not kept as defaults, or not done:

- In-process shim/codegen (spawn/IPC). Unapproved in `ideas.md`; would not close the LLVM vs Forge native `-O3` gap.
- Faster linker. Host is GNU ld 2.42; no mold/lld swap measured.
- Portable `ZRUST_CARGO_SETS` (still keys the real workspace path; Apple Silicon only).
- Fast no-op before Cargo. The harness calls Cargo directly.
- Default-on remapping without a cache: later cli/workspace series also slowed for nightly, so that was not isolated; remapping now follows the caches.
- [after-cliws.jsonl](after-cliws.jsonl) (3 runs, later on the same host, caches unset) is slower for **every** tool including nightly (cli debug clean 153 vs the 5-run baseline 135). It is not a default-path regression of this change.

## 30–40% better than Forge?

| Benchmark where Forge v0.2.4 won | After | 30–40% better than Forge? |
| --- | --- | --- |
| Second checkout, cli debug | 53 vs 25 ms | **No.** 3.2× better than old ZRust, still 2.1× slower than Forge. |
| Second checkout, workspace debug | 55 vs 45 ms | **No.** 5.0× better than old ZRust, 22% slower than Forge. |
| tokio debug clean | not improved (no cache on a first clean) | **No.** 1114 vs 833 ms. Frontend + codegen, not a store miss. |
| tokio / cli / workspace **release** clean and body | not improved | **No.** ZRust release is LLVM; Forge is its own backend. Measured gap on tokio release clean: 1993 vs 1167 ms (~1.7×). Native `-O3` / release codegen is out of reach of this experiment. |
| Stripped binary size | unchanged | **No.** |
| cli/workspace cold debug | Forge did not win here | ZRust already comparable or ahead. |

## Files

| File | What |
| --- | --- |
| [host-pre.txt](host-pre.txt) | `uname`, CPU, memory, rustc and Forge `--version` before the first series |
| [baseline.jsonl](baseline.jsonl) | cli + workspace, 5 interleaved runs, Forge `--no-store` |
| [tokio.jsonl](tokio.jsonl) | tokio-rt fixture, 3 runs |
| [cross.jsonl](cross.jsonl) | second checkout, object cache only (ZRust before) |
| [after-cross.jsonl](after-cross.jsonl) | second checkout with `ZRUST_CRATE_CACHE` |
| [after-cliws.jsonl](after-cliws.jsonl) | cli + workspace after the driver change (no crate cache; remap off unless a cache is set) |
