---
status: in progress
priority: P1
complexity: 5
readiness: 100%
agent: Anthropic / claude-opus-5-5
---

# T41. JIT mode passes the debug-build bar

JIT mode (`zrust-jit`, docs/ZJIT.md "JIT mode (opt-in)") skips the link of test programs, but its speed does not
count while it fails what an ordinary debug build gives: identical output and exit codes, source breakpoints,
unwinding with `Drop`, and Cargo's default dev profile. Three gaps are documented today:

1. It is only run with `-C debuginfo=0`. It must work with `debuginfo=2`, the dev profile's default.
2. LLDB does not see JIT-ed code: no source breakpoints, raw addresses in backtraces.
3. A panic across zjit frames of several codegen units of an rlib can abort ("failed to initiate panic, error 5").

Done means each of the three works and has a regression test on macOS arm64 in `zig build test`, or a written
account in docs/ZJIT.md of what stays blocked and why; the ordinary object path is unchanged (`mise run ci`); the
cost of debugger registration on a JIT run is measured.

## Execution plan

1. Reproduce each gap with a small program: a dependency rlib built into several CGUs whose panic crosses them and
   runs a `Drop`, built in JIT mode with and without `-C debuginfo=2`.
2. Debug info: find what breaks with `debuginfo=2` (the `ld -r` merge in `zrust-jit-ld`, the manifest, or JITLink on
   the `__DWARF` sections) and fix it in `src/jit_main.zig`.
3. LLDB: turn on ORC's debugger support (`LLVMOrcLLJITEnableDebugSupport`, the GDB JIT interface:
   `__jit_debug_register_code` / `__jit_debug_descriptor`, both in libLLVM) in the runner; check with
   `xcrun lldb -b` that a source-line breakpoint resolves, stops and backtraces symbolicated.
4. Unwinding: find why the unwinder loses the way between objects (JITLink's compact-unwind handling vs. what zjit
   writes) and fix it where it belongs: the runner's JIT setup, or DWARF CFI from zjit (pyrlyn/zjit) if needed.
5. Tests in `build.zig` next to `addJitModeTest`: the multi-CGU rlib panic program, and an LLDB batch check.
6. Measure a JIT run with and without debugger registration; update docs/ZJIT.md; `mise run ci`; open the PR.
