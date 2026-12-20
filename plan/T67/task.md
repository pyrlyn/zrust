---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T67. Recheck edited library bodies without launching Cargo

1. Extend the opt-in warm path in src/mir_main.zig and src/mir/ with a verified rustc invocation for the selected library. Keep unchanged hits and the standard Cargo path available.
2. Recheck edited root sources with rustc in isolated output storage only when all dependency, configuration and toolchain evidence still matches. Revalidate the new graph and imports, reject compiler errors, and refresh both MIR and warm records safely.
3. Observe actual compiler and Cargo invocations in scripts/test_mir.py. Exercise changes to root and dependency inputs, failures, invalidation and repeat runs. Run the MIR and backend gates.
4. Compare stock Rust, T66 and T67 on pinned rust-analyzer through real body and dependency edits, including actual ZJIT execution. Publish reproducible results, raw data and limits in a separate draft PR.
