---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T69. Restart after a transitive dependency edit without Cargo

1. Capture the checked rustc commands and prove a unique workspace edge below the native parser using the existing Cargo evidence in src/mir.
2. Rebuild the edited transitive library, its parser consumer and the caller MIR in order using private artifacts. Invalidate the adapter and recheck the graph before publishing a new warm index.
3. Test compiler observation, repeated edits, failure paths, corruption, races and fallbacks in scripts/test_mir.py. Keep the previous runner modes and backend gates passing.
4. Compare stock Rust, T68 and T69 on the pinned rust-analyzer checkout. Publish the exact fixture, measured boundaries, raw data and reproduction steps in a separate draft PR.
