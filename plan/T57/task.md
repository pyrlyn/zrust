---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Codex / GPT-6
---

# T57. Cold build through the first checked editor answer

Measure a fresh strict debug rust-analyzer build, first server answer and total separately.
Keep prepared dependencies separate and reject tradeoffs as defaults.

## Execution plan

1. Use the saved Cargo profiles and #125 to check the critical edges. Trace the compiler and native launcher separately.
2. Rank falsifiable hypotheses and prototype the best candidates in the strict path.
3. Extend the existing cold and editor scripts for paired runs, audit the artifacts and test correctness.
4. Publish observations and decisions, including noise and any missing evidence, in a draft PR.

## Results

[Code, measurements and decisions](../../docs/perf/t57/results.md). Neither switch is a default. Review remains open.

## Follow-up

Repeat both paired comparisons on an idle Mac. Record competing CPU activity for each pair, preserve strict and LSP checks, publish the raw observations and distinguish contaminated intervals.

[Monitored repeat](../../docs/perf/t57/recheck/results.md) completed. Both trial switches stay opt-in.
