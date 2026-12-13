---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Anthropic / claude-opus-5-5
---

# T40.3. Compile rust-analyzer

The T40 benchmark adds rust-analyzer (commit `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`) as the large external
workspace. ZRust could not build it, and one of the failures hung the whole build instead of stopping it:

- `exact_div` (tracing-core): no lowering in either code generator.
- `volatile_load` / `volatile_store` (rayon-core, lsp-server, stdx): no lowering in the LLVM half.
- A fixed-array subslice whose result type no local of the body has (five functions in hir-ty): the code generator
  takes that type from the module's types, and the shim did not put it there.
- Inline assembly whose template is only comments (zmij, `asm!("/*{0}*/", inout(reg) x)`): refused by both
  code generators, and the template's string form cannot tell it from real assembly.
- The jobserver: a crate took the tokens Cargo's pipe jobserver said were free with a blocking `acquire`. Crates
  that each held some tokens while waiting for more never released any, and the build stopped for good.

Done means `cargo build -p rust-analyzer --bin rust-analyzer` with ZRust finishes and the binary runs, with a
regression test for every construct, and the full local CI passes.

## Plan

1. `exact_div`: `LLVMBuildExactSDiv`/`ExactUDiv` in `src/codegen/intrinsics.zig`; `sdiv`/`udiv` in
   `src/codegen/zjit/body.zig`. Test: `tests/run-pass/intrinsics.rs`.
2. Volatile accesses in the LLVM half: a volatile load or store of a scalar, a volatile `memcpy` of anything else,
   alignment 1 for the unaligned forms. zjit keeps refusing them (its GVN may merge loads), so such a unit goes to
   LLVM. Test: `tests/run-pass/volatile.rs`.
3. Subslice: the shim (`shim/src/encode.rs`) interns the result type of every subslice projection. Test: a case in
   `tests/run-pass/array_subslice.rs` where the subslice is reached through a reference.
4. ZRMIR 13: `inline_asm.instruction_free`, which the shim decides from rustc's template pieces; both code
   generators copy every input to its output and jump on. Test: `tests/run-pass/bare_asm.rs` (zjit strict and
   `-O`).
5. Jobserver: ask for the tokens through a helper thread and wait at most 2 ms (`shim/src/backend.rs`).
6. Verify: `mise run ci`; build rust-analyzer with ZRust and run `rust-analyzer --version`.
