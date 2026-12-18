---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: Anthropic / claude-fable-5-2
---

# T49. Build and test regex and ripgrep in strict mode

The rest of phase A8's crates (`docs/AGENT_PROMPT.md` §9). serde passes all 479 tests through zjit alone. regex and
ripgrep need one thing zjit does not have: a NEON vector argument beside a result in memory or in a pair, which
`aho-corasick` uses. It is also the first reason for a refusal among generated programs
([report](../../docs/perf/2026-12-t49-strict-crates.md)).

The change in `pyrlyn/zjit` is merged ([#129](https://github.com/pyrlyn/zjit/pull/129)); the owner approved it and the
bump of its pin here.

Done when `zrust cargo test --workspace` passes the same tests as stock rustc on regex 1.13.2 and ripgrep 16.0.0, with
every counter of the LLVM backend at zero.

## Plan

1. `pyrlyn/zjit`: accept a vector parameter or argument beside `sret` and beside a pair on AArch64 (`typeCheck` and
   `checkVectorShapes` in `src/core/ir.zig`; the code generator already places them); check both directions against
   Clang, and keep the refusals that stay. A local experiment passed both crates this way (the report).
2. Here: the new pin, the checks in `src/codegen/zjit/body.zig` and a strict run-pass program.
3. The crates and difftest seeds 2 to 4 again, and the report.
