# rust-analyzer: ZRust, nightly, Forge and stable

Debug builds of the `rust-analyzer` binary of rust-analyzer at commit
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` (release tag 2026-12-07), measured with `scripts/bench_cargo.py`
(`--cases rust-analyzer`, see `docs/perf/cargo.md`). Five rounds per tool, the tools alternating in each round,
20 leaf body edits per round (100 samples per tool), one public API edit per round.

## Setup

- Machine: Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1 (`Darwin arm64`), linker `ld-27106.1`. The machine was shared
  with other work during the run (load average between about 5 and 15), so the p95 columns carry that noise.
- Harness: commit `c04496f` of this branch. It copied the checkout without `.git` and `target`; the checkout had no
  ignored files (`git status --ignored`), so the trials built exactly the files of the pinned commit, which is what
  `7990017` now enforces.
- ZRust: built from PR #77 (`0449c06`: main at `f7a7b93` plus T40.3), without T40.1. Frontend nightly-2026-11-24
  (rustc 1.102.0-nightly `20fe935d5`), mixed path: zjit for every unit it compiles, LLVM for the rest.
- nightly: the same nightly-2026-11-24 with its own LLVM backend.
- Forge: v0.2.0 (`3d67651f`), on stable 1.100.1. stable: rustc 1.100.1.
- `-j16`, Cargo's dev profile as the project sets it, a disposable target directory and `HOME` per trial,
  dependencies fetched before timing.

```sh
python3 -B scripts/bench_cargo.py --out "$out" --tools nightly zrust forge stable --forge "$forge" \
    --cases rust-analyzer --project-src "$out/rust-analyzer" --profiles debug \
    --jobs 16 --runs 5 --edits 20 --check --min-free-gib 10
```

Raw rows: `rust-analyzer-raw.jsonl` (the list of rebuilt crates replaced by its length); host and tool hashes:
`rust-analyzer-host.json`.

## Results

Seconds, p50 / p95, wall time until Cargo finishes and the binary prints the version its edit expects.

| Tool | Clean | No-op | Body edit | API edit | `cargo test` | Switch to `--release` |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| nightly | 35.98 / 39.05 | 0.45 / 0.62 | 2.78 / 3.15 | 3.85 / 3.98 | 27.6 | 57.9 |
| ZRust | 40.53 / 43.04 | 0.52 / 0.59 | 2.84 / 3.20 | 6.45 / 7.14 | 29.6 | 62.0 |
| Forge | 42.64 / 49.01 | 0.66 / 0.96 | 2.75 / 3.12 | 4.93 / 5.42 | 27.3 | 41.7 |
| stable | 40.18 / 43.93 | 0.69 / 0.90 | 2.77 / 3.18 | 3.81 / 4.22 | 29.7 | 54.5 |

`cargo test` and the switch to `--release` ran once per tool (round 0).

| Tool | Peak RSS, clean | Target directory after clean |
| --- | ---: | ---: |
| nightly | 1.45 GiB | 3.01 GiB |
| ZRust | 1.44 GiB | 2.91 GiB |
| Forge | 1.16 GiB | 2.65 GiB |
| stable | 1.28 GiB | 3.27 GiB |

All 472 rows succeeded. lldb resolved a breakpoint at `version.rs:28` in `VersionInfo::fmt` for every tool.

## ZRust's share of LLVM

- Clean build: zjit compiled 6165 of 6334 units; 169 units (2.7%) in 39 of 238 `zrust-codegen` runs went to
  LLVM, the same in every round.
- Body edit: rustc's incremental cache gave 385 of 388 units; 3 were compiled. The harness cannot tell which
  provider compiled them, since Cargo replays the cached crates' standard error and its lines cannot be matched to
  crates (`replay_possible` in the rows).
- API edit: 262 of 775 units came from the cache. `ide` and `rust_analyzer` reused none of their 256 units each,
  where stock rustc reuses all of them. The cause and its fix are T40.4.

## Conclusion

- ZRust is not faster than nightly or Forge on rust-analyzer today. Body edits are within noise of each other for
  all four tools (about 2.8 s p50); clean builds are slower than nightly by about 4.5 s; the API edit is the
  largest gap, 6.45 s against 3.85 s for nightly and 4.93 s for Forge.
- Forge runs on stable 1.100.1 and ZRust on nightly-2026-11-24, so the frontends differ and the two are not
  ranked against each other directly (`direct_ranking: false` in the host file); nightly is ZRust's baseline.
- These are ahead-of-time debug builds on the mixed path. They say nothing yet about a ZJIT-only debug build or
  JIT mode, which T42–T46 cover.
