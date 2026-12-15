---
status: in progress
priority: P0
complexity: 5
readiness: 5%
agent: Anthropic / claude-opus-5-5
---

# T43. zjit compiles all of a strict debug build of Tokio's tests and rust-analyzer

Debug, `cargo run` and `cargo test` builds are to go through zjit only, with no silent fallback to LLVM
(`ZRUST_BACKEND=zjit`; the strict flag and the profile split are T42). Today a mixed debug build of rust-analyzer
(ab4c80c6aaef780c7f046b53bf5ecb54be4715ea) compiles 6165 of 6334 units with zjit and sends 169 to LLVM; Tokio's test
targets were all on zjit at T35 under `auto`, but never checked under `zjit`.

Done means: `ZRUST_BACKEND=zjit` builds of Tokio's test targets (`scripts/bench_tokio.py`, docs/BENCH_TOKIO.md) and
of rust-analyzer finish with zero LLVM fallbacks; the Tokio tests pass and the rust-analyzer binary behaves as with
stock rustc; every construct zjit learns has a run-pass test against the pinned rustc (`// zjit: strict` where
possible) and a negative test where something must still be refused. Anything zjit cannot do is named here as an
explicit blocker.

Execution plan:

1. **Refusal report (T43.1).** Build Tokio's test targets and a copy of rust-analyzer with `ZRUST_ZJIT_VERBOSE=2`
   under `auto`, so every refusal of every unit is listed; summarise with `scripts/zjit_coverage.py
   --require-full-refusals`, grouped by construct, with the crates and units each reason alone keeps on LLVM. Then
   one `ZRUST_BACKEND=zjit` build of each, to catch what `auto` hides (build scripts, proc macros, units that never
   print a line). Commit the report as `docs/perf/2026-12-t43-refusals.md` with the raw summary under
   `docs/perf/data/`.
2. **Constructs, most-blocking first** (one subtask and PR each, T43.2, T43.3, ...). Candidates before the report:
   volatile loads and stores (a volatile memory op in zjit that GVN and dead-store elimination never touch, not a
   plain load), atomics and fences that still need the LLVM helpers, thread-local statics and their thread-exit
   destructors, inline asm with effects beyond the comment-only blocks of T40.3 (#77), then missing ABIs, SIMD,
   intrinsics and types. Instructions and their semantics go into pyrlyn/zjit (clone in
   `~/GitHub/_worktrees/zjit-t43`, PRs there); ZRust carries the MIR semantics over in `src/codegen/zjit/body.zig`
   and bumps the zjit pin in `build.zig.zon` in the PR that needs it.
3. **Tests.** Each construct gets a `tests/run-pass/*.rs` program compared against the pinned rustc, with
   `// zjit: strict` where the program allows it, and a negative test where a neighbouring form must still be
   refused. No stubs, no dropped effects.
4. **End-to-end check.** Strict builds of both projects on macOS arm64: zero `zjit refused` lines and an audit with
   `llvm_compile=0 llvm_helpers=0`; Tokio's tests run as in docs/perf/2026-12-t35-tokio-recheck.md;
   `rust-analyzer --version` and a short analysis run (`analysis-stats` on a small crate) match stock rustc.

Dependencies: T40.3 (#77) for `exact_div`, subslice types and comment-only inline asm; the first PR that needs it is
based on its branch or waits for its merge. Each PR states the PR it depends on, carries `mise run ci` on macOS
arm64 and GitHub CI on its exact commit, and is merged alone.

Check: `zig build test-run-pass`, `mise run ci`, `scripts/zjit_coverage.py` over the strict build logs.
