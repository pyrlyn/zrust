---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T66. Reuse checked MIR and adapters without starting Cargo or rustc

1. Add an opt-in preflight in src/mir_main.zig and src/mir/ ahead of the T65 compiler queries. Capture a bounded, verifiable input set for supported Cargo libraries, including the actual toolchain, project, dependencies, configuration and environment.
2. Revalidate the checked graph, adapter and inputs on repeat launches. On missing or uncertain evidence use the checked Cargo path. Keep the existing defaults and refuse unsupported execution.
3. Observe actual tool invocations in tests, exercise edits, unsafe entries, unsupported inputs and concurrent writers, and run the MIR and backend gates.
4. Compare stock Rust, T65 and the new path on pinned rust-analyzer, including real edits, cold launches and repeated hits. Publish raw data, timings, limits and reproduction commands in a separate draft PR.
