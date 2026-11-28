# Roadmap

Approved work that is not in `plan/` yet. Phases and their exit criteria are defined in [`docs/AGENT_PROMPT.md`](docs/AGENT_PROMPT.md) §9.

- **Phase A7 — real-world semantics**, the part after the first four (what the std test programs need, unwinding,
  attributes, and debug info): the rustc UI subset (`tests/ui-subset.txt`) with its runner, at a 90% pass rate.
- **Phase A8 — crates and performance.** `zrust cargo build` on serde, regex and ripgrep; parallel CGU codegen.
