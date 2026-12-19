---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T65. Reuse checked MIR across processes

1. Add an optional private cache in src/mir_main.zig and src/mir/ that retains checked MIR for the Cargo runner. Reuse the current input identity and validation helpers. Skip root rustc analysis only on a verified hit.
2. Bind reuse to actual compiler inputs, source and dependency contents. Invalidate on edits, fail closed for unsupported inputs and preserve the existing execution paths.
3. Exercise separate processes, bypasses, invalidation, broken entries and compiler errors with an independent observer. Run MIR and backend regressions.
4. Compare stock Rust, T64 and checked MIR reuse on pinned rust-analyzer, including edits and repeated launches. Publish reproducible timings, limitations, tests and a separate draft PR.
