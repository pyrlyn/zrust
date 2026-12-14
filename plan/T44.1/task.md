---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Anthropic / claude-opus-5-5
---

# T44.1. A Mach-O arm64 linker in memory for the JIT runner

Part of T44. The linker the runner is to use instead of LLVM ORC, with its unit tests; nothing calls it yet (T44.2
does). `src/jit/macho.zig` reads objects and archives, `src/jit/link.zig` resolves symbols, lays the program out in
one zjit `JitImage` and relocates it, `src/jit/unwind.zig` builds and registers its `__unwind_info`, `src/jit/tls.zig`
serves native and emulated thread-locals, `src/jit/debug.zig` and `src/jit/gdb_jit.zig` register code with debuggers.

Done means: `zig build test-jit-link` passes on macOS arm64, including a program of two objects written by zjit's
`object.Module` (calls, stubs, GOT and page loads, data pointers, thread-locals in two threads); the zjit pin has
`JitImage` (pyrlyn/zjit#120); `mise run ci` and GitHub CI pass.
