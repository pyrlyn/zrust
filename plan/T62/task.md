---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T62. Run a rust-analyzer library function through Cargo, MIR and ZJIT

Exercise the unchanged, pinned parser crate on Apple Silicon. Keep the experiment separate from normal Cargo builds and the existing single-file mode.

1. Let Cargo resolve and prepare dependencies. Use the dump-only shim to select a monomorphic library root and its direct local call graph after Rust checks.
2. Extend the Zig runner with a persistent Unicode scalar sweep, checked char and bool support and a narrow native adapter for a hot predicate.
3. Compare every valid input with a stock Rust oracle. Exercise the first native return, disabled promotion, unsupported reachable code and repeat launches.
4. Record reproducible measurements for dependency preparation, frontend, export, first result, promotion and the complete sweep. Document scope, results and verification in a separate PR on T61.
