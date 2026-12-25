---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Codex / GPT-6
---

# T55.2. Compact small dependents selectively

Test an opt-in strict debug layout in #117 without changing release or the default. Protect incremental edits in larger libraries.

1. Port the T58 three-way workload and monitor. Account for transitive reuse and the restored launcher in T55.
2. Respect explicit compiler settings and separate layout identities. Exercise the size boundary, invalidation and real outputs.
3. Compare current main, unmodified #117 and the candidate on wide and deep graphs, including local dependent edits, with monitored background activity.
4. Publish raw observations, paired ranges, native counters and a decision in the same draft.

The implementation remains opt-in. See the [measurements and decision](../../docs/perf/t55/layout/results.md). Pending review.

## Follow-up on API edits

1. Profile the existing c100 and c199 misses separately from comparisons, in particular launcher input checks.
2. Shorten the critical path in `src/cargo_reuse.zig` while retaining byte checks, locking, diagnostics and fail-closed behavior.
3. Exercise invalidation and corruption through the installed driver. Repeat the monitored T58 workload against main and the previous PR head, including prepared 50 and 200 library body edits.

The [API edit report](../../docs/perf/t55/api/results.md) compares the previous and
updated driver with main. The prepared body counts hold. API parity remains open.
