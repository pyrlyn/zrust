---
status: in progress
priority: P0
complexity: 2
readiness: 30%
agent: OpenAI / GPT-6
---

# T46.3. Respect build script probe directories

The strict rust-analyzer run showed proc-macro2, anyhow and thiserror probes
being rejected before rustc saw their input. They run rustc under OUT_DIR.

## Execution plan

Recognize subdirectories of the Cargo unit output in src/main.zig. Cover
debug, release and unknown paths in driver tests. Verify real metadata probes,
the profile matrix, rust-analyzer and mise run ci.
