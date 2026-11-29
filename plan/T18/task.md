---
status: done
priority: P1
complexity: 4
readiness: 100%
agent: Grok Bot
---

# T18. A zjit code generator for unoptimized builds

The roadmap item "a code generator on `pyrlyn/zjit` for unoptimized builds": at opt-level 0 a codegen unit is lowered
from ZRMIR to zjit's IR and written as an object file by zjit, without LLVM. `-O` and release builds stay on LLVM.
`ZRUST_BACKEND=llvm|zjit` overrides the choice.

The capabilities zjit lacked come first, in zjit itself: Mach-O and ELF relocatable objects for arm64 and x86-64 (with
relocations, symbols and data sections) and IR beyond integers (floats, frame slots, symbol addresses, narrow memory
accesses). zrust takes zjit as a Zig package pinned to the merged commit; no zjit code is copied into zrust.

Done means: an unoptimized build goes through zjit unit by unit, falling back to LLVM for a unit zjit refuses (with
the reason named), test programs built by zjit alone link and run, LLVM's tools read zjit's objects, and tokio's test
build still succeeds and passes, measured against LLVM and stock Cargo.

## Execution plan

1. zjit: object output and the IR it needs, with tests that read the objects with LLVM 22's tools and link and run
   them (pyrlyn/zjit#86).
2. zjit: a `build.zig.zon`, so it can be a Zig package.
3. zrust: `src/codegen/zjit.zig` (symbols, statics, allocations, the entry and allocator shims) and
   `src/codegen/zjit/body.zig` (MIR bodies), mirroring `src/codegen/function.zig` without LLVM.
4. zrust: backend selection in `codegen.compile`, `ZRUST_BACKEND`, `ZRUST_ZJIT_VERBOSE`.
5. Tests: `zjit: strict` run-pass programs (a float one among them), an object check with `llvm-readobj` and
   `llvm-objdump`, the refusals.
6. tokio: `scripts/bench_tokio.py` with the zjit default, `ZRUST_BACKEND=llvm` and stock rustc.
