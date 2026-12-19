---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Codex / GPT-6
---

# T58. Narrow reuse after a body edit

Reuse unchanged dependent artifacts for a proven subset of strict debug builds. Always rebuild the edited crate and relink the executable. Keep every uncertain case on the normal path.

## Execution plan

1. Review the metadata and wrapper costs in #117. Limit the eligibility and avoid a second compiler wrapper.
2. Implement an opt-in experiment and verify changed output and metadata consistency in a real Cargo graph.
3. Test invalidations and compare alternating builds with the growth fixture, including cold and API costs.
4. Record results and remaining limitations in a draft PR.

## Results

[Prototype, checks, timings and limitations](../../docs/perf/t58/results.md). Keep it opt-in. API miss cost, storage and review remain open.
