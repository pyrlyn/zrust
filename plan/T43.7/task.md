---
status: in progress
priority: P0
complexity: 2
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T43.7. Comment-only inline assembly barriers in zjit

Part of T43. zmij, which rust-analyzer formats floats with, hides its table pointers from the optimizer with
`asm!("/*{0}*/", inout(reg) x)`. The block has no `pure, nomem`, so it is a compiler barrier, and zjit refuses it ("an
inline assembly optimization barrier": 9 refusals, the last unit of zmij with T43.8). Done means zjit compiles such a
block as a compiler barrier with the same effect as LLVM's, and tests prove it.

Execution plan:

1. `src/codegen/zjit/body.zig` `lowerBareAsm`: a block that cannot be elided is the call of the single-thread fence
   helper (`compiler_fence(SeqCst)`), between the reads of the inputs and the writes of the outputs. No memory access
   moves across that opaque call. Without `--helpers` there is no helper to call, so it stays refused.
2. `tests/support/bare-asm-barrier.sh`: still refused without helpers; with them, the object calls the fence helper,
   and the helper object defines it.
3. `tests/run-pass/asm_barrier.rs` (`zjit: strict`): zmij's pattern and a barrier between two stores, compared with
   stock rustc.

Check: `mise run ci`.
