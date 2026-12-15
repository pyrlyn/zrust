---
status: in progress
priority: P0
complexity: 4
readiness: 20%
agent: OpenAI / GPT-6
---

# T46.2. Measure strict debug through an editor result

Use a private copy of the pinned rust-analyzer and an LSP client. Verify the
server version and the symbol it returns for a newly opened Rust buffer.

## Execution plan

Reuse cargo_external, backend_audit and incremental counters. Record all
three configurations over cold, unchanged, interleaved edits, API, feature
and rollback. Profile a separate edit. Run the benchmark and its tests
through mise, and report the raw rows with their measurement boundaries.
