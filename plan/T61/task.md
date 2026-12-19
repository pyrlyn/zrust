---
status: in progress
priority: P2
complexity: 5
readiness: 100%
agent: OpenAI / GPT-6
---

# T61. Start a checked single-crate program on MIR and tier one hot function

Measure whether a small Apple Silicon CLI can produce a correct result before paying for full object generation and linking. Keep the experiment opt-in.

1. Export one checked, monomorphized unit through the shim's dump-only boundary. Reuse the binary ZRMIR decoder in an isolated Zig runner built by a separate build step.
2. Validate a scalar subset before execution. Count function entries, try synchronous ZJIT once and dispatch only later calls to executable memory. Trace actual returns.
3. Compare fixtures with the pinned compiler, including rejections, overflow and disabled promotion. Check existing backend gates.
4. Add a separate alternating benchmark for source, prepared, edited and steady execution, record raw observations and limitations, and submit a draft PR. Leave other agents' caches, parallel work and link paths alone.
