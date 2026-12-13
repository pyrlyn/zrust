---
status: in progress
priority: P1
complexity: 4
readiness: 85%
agent: OpenAI / GPT-6
---

# T39. Defer the LLVM identity in auto object caching

All 22 CLI units compiled natively, yet the cache loaded LLVM and queried its version.
Separate auto native objects from fallback keys in src/codegen_main.zig and src/object_cache.zig.
Check cold and warm native requests, strict rejection of cached fallback objects, optimized
output, helper recovery and interleaved Cargo builds with distinct checkout paths.
