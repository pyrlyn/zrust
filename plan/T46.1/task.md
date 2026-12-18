---
status: in progress
priority: P0
complexity: 2
readiness: 70%
agent: OpenAI / GPT-6
---

# T46.1. Verify strict debug from cache to the native runner

Make the salt test independent of startup delays. Exercise mixed-cache
refusals and audited debug, release and bench profiles. Run the existing
unwind and LLDB test with no LLVM provider in the installation.

## Execution plan

Use the support scripts under tests/support, drive them with the existing
build steps and verify the pinned compiler with mise run ci. Check delayed
and concurrent salt probes on Apple Silicon.
