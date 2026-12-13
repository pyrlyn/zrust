---
status: in progress
priority: P1
complexity: 3
readiness: 15%
agent: OpenAI / GPT-6
---

# T38. Bound incremental identity hashing memory

The shim reads all three backend images for every incremental crate. Measure that cost on T37's
CLI and workspace, then use rustc's streaming file digest in shim/src/backend.rs. Preserve the
content check for every input. Verify reuse, same-size mutations, unchanged codegen, source
locations, panic handling and Cargo edits. Report regressions alongside any speedup.
