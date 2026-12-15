---
status: in progress
priority: P0
complexity: 2
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T43.9. Single-register casts on the Apple ARM64 stack in zjit

Part of T43. After T43.2 to T43.8, three rust-analyzer units still fall back to LLVM because zjit refuses "passing an
integer narrower than 64 bits on the stack (unproven Apple ARM64 ABI shape)" (12 refusals in `hir_ty` and
`gen_lsp_types`), and one because of "mixing packed named stack arguments with an unproven cast layout" (1 refusal in
`gen_lsp_types`). Both come from aggregates of at most 8 bytes that the Rust ABI casts to one integer (`i24`, `i32`,
`i48`, ...) and that land past x7. Done means zjit passes such an argument in the slot LLVM gives it, and tests prove
it against stock rustc and Clang in both directions.

Execution plan:

1. `src/codegen/zjit/body.zig`: `castShape` gives a cast of one register a known stack shape, the slot of its integer
   rounded up to a power of two (`unit`), read zero-extended; a cast of several registers keeps the legacy refusal.
   Parameters and call arguments both use it.
2. `tests/support/wide_pair_abi_*.rs`: `cast_stack` with Rust ABI `Rgb`, `[u8; 2]`, `[u16; 2]`, `[u8; 6]`, `[u8; 7]`
   and a `u8` on the stack, stock caller with zjit callee and the reverse.
3. `tests/support/darwin_packed_named.{rs,c}`: the C struct passed as `i64` before an `i8` is now accepted and checked
   against Clang both ways; the negative control becomes a 12-byte struct passed as `[2 x i64]`.
4. `docs/ZJIT.md`.

Check: `mise run ci`; the rust-analyzer measurement with the combined compiler.
