---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T68. Restart after editing a native dependency without Cargo

1. Record the verified rustc invocation of a direct workspace dependency on the checked Cargo path. Extend the opt-in library runner under src/mir with a narrowly validated dependency edit path.
2. Compile the changed dependency in private storage and check the caller against its new artifacts. Revalidate the reachable MIR, build and verify the ABI adapter, and bind reuse to the exact new generation without modifying Cargo outputs.
3. Observe real compiler and Cargo invocations in scripts/test_mir.py. Test invalidation, failure, repeat use, concurrent changes and preservation of the last checked result. Run the MIR and backend gates.
4. Compare stock Rust, T67 and T68 on the pinned rust-analyzer parser dependency edit. Publish reproducible timings, correctness evidence, scope and limits in a separate draft PR.
