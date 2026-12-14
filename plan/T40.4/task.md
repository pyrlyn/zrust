---
status: in progress
priority: P1
complexity: 2
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T40.4. Keep downstream units after a public API edit

The rust-analyzer benchmark (`docs/perf/t40/rust-analyzer.md`) found ZRust's API edit at 6.45 s p50 against
3.85 s for nightly: after a new `pub fn` in `ide-ssr`, `ide` and `rust_analyzer` reused none of their 256 codegen
units each, where stock rustc reuses all of them. rustc's dependency graph (`-Zquery-dep-graph -Zdump-dep-graph`)
shows every `CompileCodegenUnit` task reading `visible_parent_map`, which walks the modules of every crate:
rustc_public names definitions through `def_path_str`, which prints visible paths.

Done means a public item added upstream leaves the units of a dependent crate reused, with a regression test, and
an A/B on rust-analyzer shows the API edit's time.

## Plan

1. Encode the units with visible paths off (`with_no_visible_paths!` around the encoding in
   `shim/src/backend.rs`); rustc's own code generators name items by definition paths too. Names in reports the
   shim prints after `zrust-codegen` answers keep their visible paths.
2. Test: `tests/support/upstream-api-reuse.sh` (two crates, a new `pub fn` upstream, `reused 8 of 8` downstream),
   step `test-upstream-api-reuse`.
3. A/B on rust-analyzer, alternating T40.3 and T40.4, API and body edits; `mise run ci`.
