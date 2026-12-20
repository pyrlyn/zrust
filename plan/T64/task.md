---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T64. Reuse a checked native MIR adapter across processes

1. Add an explicit private adapter cache to the Apple Silicon runner in src/mir_main.zig and src/mir/. Keep fresh Cargo analysis, MIR validation and the T63 opt-out path.
2. Bind cached code to the compiler, sysroot, adapter, target, options and actual native dependency inputs. Verify integrity and the parser symbol edge on private copies before loading. Publish atomically after successful binding.
3. Exercise hits, direct and transitive edits, broken entries, rejected inputs and multi-process behavior in scripts/test_mir.py. Prove that a hit skips building the adapter.
4. Compare cold, prepared and edited rust-analyzer sweeps with stock Rust and uncached T63. Publish data, reproducible commands, limits and verification in a separate draft PR.
