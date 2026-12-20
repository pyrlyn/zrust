---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T70. Restart after an edit to a shared dependency without Cargo

1. Extend the opt-in path in src/mir with evidence for every affected consumer of a selected workspace dependency below the native parser. Prove the complete set from compiler invocations and the Cargo graph.
2. Rebuild the changed library and affected consumers in dependency order, check the caller MIR and bind the adapter against matching private artifacts. Keep Cargo outputs immutable and verify inputs again before publication.
3. Observe rustc and Cargo invocations, invalidation, failure, corruption, subsequent edits, missing evidence and races in scripts/test_mir.py. Run MIR and backend gates.
4. Compare stock Rust, T69 and T70 with a shared dependency in the pinned rust-analyzer workspace. Publish reproducible measurements, correctness evidence and limits in a separate draft PR.
