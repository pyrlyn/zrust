---
status: in progress
priority: P0
complexity: 5
readiness: 70%
agent: OpenAI / GPT-6
---

# T54. Reduce live storage for native Tokio tests

Measure the live target of the pinned 190-harness Tokio workload before and
after edits, including every cache and debug input. Aim for 200,000,000
bytes while retaining incremental reuse, native execution and debugging.
Keep archive packing out of the edit path.

## Execution plan

1. Reproduce T24 and attribute retained bytes including metadata and sessions.
2. Reuse the native runner and incremental work products where possible.
   Verify edits, rollback, tests, LLDB, panic traces and the debug speed gate.
3. Report exact sizes and limits, and run the full local and hosted CI suites.
