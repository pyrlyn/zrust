---
title: "T40.4: units without visible paths"
tags:
  - zrust
  - research
---

# T40.4: units without visible paths

A/B on rust-analyzer `ab4c80c`, debug, `-j16`, `ZRUST_INCREMENTAL=always`, one source copy and one target
directory per build, the two builds alternating: `base` is T40.3 (`0449c06`, PR #77 before the owner's asm barrier
commit), `new` is T40.4 on top of it. Each round adds a new `pub fn` to `crates/ide-ssr/src/lib.rs` (API edit), then
changes the version string in `crates/rust-analyzer/src/version.rs` (body edit); the binary's `--version` shows each
edit. Same machine as `rust-analyzer.md`, shared with two other sessions' builds. Raw rows: `visible-paths-ab.tsv`
(tool, step, exit status, seconds, units reused from rustc's incremental cache, `--version`).

| Edit | T40.3 p50 (min–max) | T40.4 p50 (min–max) | Units reused |
| --- | ---: | ---: | --- |
| API, 8 rounds | 6.75 s (6.25–10.78) | 3.89 s (3.51–8.01) | 262/775 → 774/775 |
| Body, 8 rounds | 2.97 s (2.84–3.13) | 2.96 s (2.81–3.21) | 385/388 both |

Paired by round, the API edit is 2.99 s faster at the median; the body edit does not change.
