---
status: in progress
priority: P0
complexity: 5
readiness: 65%
agent: OpenAI / GPT-6
---

# T55.1. Reuse strict debug dependents after a position-preserving edit

Continue [T55](../T55/task.md) from the verified revision of #117 in a separate branch. Keep Cargo in charge.

1. Fail before artifact notification on a partial interface hash rewrite in the shim. Exercise a real compilation with a failed second write.
2. In the Zig Cargo driver, validate inputs, output integrity and the T52 list before replaying a successful compilation.
3. Check changed answers, reasons for misses, diagnostics and the next incremental build in a small workspace.
4. Record alternating runs, compiler counts, store size and provider audits under docs/perf/t55. Report missing measurements explicitly.

[Initial A/B and outstanding measurements](../../docs/perf/t55/reuse.md). Keep this task open through the
rust-analyzer check and review of the cold and API regressions.
