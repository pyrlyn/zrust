---
status: in progress
priority: P0
complexity: 3
readiness: 70%
agent: Anthropic / claude-opus-5-5
---

# T43.4. 128-bit integers in pairs, saturating arithmetic, bit counts and float casts

Part of T43. The largest group of rust-analyzer's zjit refusals is "an integer of 128 bits" (23 units): Rust ABI
scalar pairs with a 128-bit half, such as `Option<i128>` (`Option::map` in hir-ty's MIR evaluator, rustc_apfloat,
rayon ranges). The same crates also need `cttz`/`ctlz`, `saturating_add`/`saturating_sub` and casts from floats on
128-bit integers. Done means zjit compiles all of them as stock rustc does, checked by a strict run-pass test and by
interop with stock rustc objects, and the refusal tests that used these constructs refuse something zjit still
refuses.

Execution plan:

1. `src/codegen/zjit/body.zig`: a Rust ABI pair with one or two 128-bit halves is passed half by half (two registers
   for a wide half, one for a narrow one) on Apple's AArch64 and x86-64 Linux; refused when it would go on the stack
   or has a float half. Saturating add and subtract from the checked ones; leading and trailing zeros and
   `bitreverse` from the halves; float to 128-bit integer through compiler-rt behind Rust's saturating checks.
2. `tests/run-pass/wide_ops.rs` (`zjit: strict`); more pair shapes in `tests/support/wide_pair_abi_*.rs`, and a
   float-and-`u128` pair as the refused shape control.
3. Refusal fixtures: `tests/zjit-refusals/wide_cast.rs` becomes `variadic_call.rs`; `many.rs` and
   `odd_sizes_mixed.rs` refuse casts between pointers and 128-bit integers; `wide_saturating.rs` moves into the
   run-pass test.

Check: `mise run ci`; the rust-analyzer refusal report loses the 128-bit reasons.
