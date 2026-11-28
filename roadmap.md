# Roadmap

Approved work that is not in `plan/` yet. Phases and their exit criteria are defined in [`docs/AGENT_PROMPT.md`](docs/AGENT_PROMPT.md) §9.

- **Phase A7 — real-world semantics**, the parts after the first (the intrinsics, `Box` casts and thread-locals the std test programs need):
  - unwinding: `invoke`, `landingpad`, `resume`, the personality function, programs built without `-C panic=abort`;
  - function and argument attributes, and what the `-O` pipelines need from them;
  - debug info: DWARF line tables;
  - the rustc UI subset (`tests/ui-subset.txt`) with its runner, at a 90% pass rate.
- **Phase A8 — crates and performance.** `zrust cargo build` on serde, regex and ripgrep; parallel CGU codegen.
