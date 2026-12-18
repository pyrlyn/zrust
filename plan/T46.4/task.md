---
status: in progress
priority: P0
complexity: 3
readiness: 10%
agent: OpenAI / GPT-6
---

# T46.4. Give strict Cargo builds a native launch path

Make the measured Apple Silicon dev configuration usable without leaving
linker flags in the shell. Keep Cargo freshness separate from older LLVM
objects, and avoid passing the JIT linker into release, bench or host tools.

## Execution plan

Add a Cargo entry in the Zig driver. Use the existing frontend fingerprint
and Cargo's dependency tracking. Exercise no-op, backend changes, changed
inputs, unsupported constructs and optimized profile controls with real Cargo.
Verify through the existing profile tests, Tokio and an LSP session.
