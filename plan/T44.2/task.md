---
status: in progress
priority: P0
complexity: 4
readiness: 70%
agent: Anthropic / claude-opus-5-5
---

# T44.2. zrust-jit runs programs with its own linker, without LLVM

Part of T44, after T44.1. `zrust-jit` links the manifest's objects with `src/jit/link.zig` instead of LLVM ORC and
links no libLLVM; `src/jit_unwind.zig` (#76's JITLink workaround) goes. Debuggers get the code only when one is
attached or `ZRUST_JIT_DEBUG` is set. docs/ZJIT.md "JIT mode" says how it works now.

Done means: `tests/jit/jit_mode.rs`, the new `tests/jit/jit_tls.rs` (native thread-locals, destructors at thread
exit) and `tests/support/jit-debug-unwind.sh` (a panic across 16 codegen units with `Drop`, LLDB breakpoint and
backtrace) pass in `zig build test`; all 190 tokio test executables pass in JIT mode with `debuginfo=0` and `2`;
`otool -L zig-out/bin/zrust-jit` shows only `libSystem`; `mise run ci` and GitHub CI pass.
