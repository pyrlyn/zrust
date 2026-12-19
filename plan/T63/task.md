---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T63. Call a native dependency from checked MIR

Extend the opt-in Apple Silicon runner to cross a verified native call boundary on pinned rust-analyzer code.

1. Identify a concrete external function using the checked Cargo graph. Bind its artifact, type and symbol in the shim and Zig driver. Preserve T61, T62 and strict mode.
2. Validate a narrow, non-unwinding scalar ABI before execution. Keep the dependency live and count real native returns separately from ZJIT calls.
3. Compare every output with the stock Rust oracle. Test reachability, incompatible signatures, missing or stale targets and repeat launches.
4. Time dependency preparation, binding, first result and steady execution separately. Publish raw data, commands, constraints and verification in a stacked draft PR.
