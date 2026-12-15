---
status: in progress
priority: P0
complexity: 5
readiness: 5%
agent: OpenAI / GPT-6
---

# T46. Verify the strict debug path through an editor request

Keep release and bench optimized. Count the time from an ordinary source save
until the edited rust-analyzer returns the expected LSP result. The targets
are 3 s median and 5 s p95 on Apple Silicon with no backend LLVM fallback.

## Execution plan

1. Check the T24 merge tree separately, including cache salt, Tokio and LLDB.
   Separate shared libtest from offline packing and report live target sizes.
2. Build the pinned stock, main and strict configurations. Exercise the native
   runner, audit including helpers and inspection, caches and release isolation.
3. Reuse the Cargo benchmark and audit helpers in scripts where applicable.
   Test freshness via LSP, alternate 20 edits, record cold, unchanged,
   API, feature and revert rows and isolate timing costs.
4. Fix measured bottlenecks or refusals independently with regression tests.
   Record raw evidence in docs/perf and run CI on each final revision.
