---
status: in progress
priority: P0
complexity: 3
readiness: 60%
agent: Anthropic / claude-opus-5-5
---

# T43.5. Halves of Rust ABI pairs on the Apple ARM64 stack

Part of T43. After T43.2–T43.4, the largest groups of rust-analyzer's zjit refusals are "passing an integer narrower
than 64 bits on the stack (unproven Apple ARM64 ABI shape)" (19 units, 126 refusals) and "mixing packed named stack
arguments with an unproven cast or pair layout" (14 units, 59 refusals): functions with many arguments such as
`tracing_core::Metadata::new`, whose `&str`, `Option<u32>` and similar pairs run out of registers. rustc passes each
half of a scalar pair as an argument of its own scalar type, which Apple's AArch64 packs on the stack at that type's
natural size and alignment, as it does a direct scalar. Done means zjit gives pair halves that exact shape, checked in
both directions against stock rustc objects, while narrow casts on the stack stay refused.

Execution plan:

1. `src/codegen/zjit/body.zig`: `pairHalfShape` (the natural shape of a pair half, shared with `directShape` through
   `scalarShape`) for the parameters and the call arguments of a pair.
2. `tests/support/wide_pair_abi_*.rs`: `pair_stack`, with `&str`, `Option<u32>`, `(bool, u16)`, `Option<i8>`,
   `(f64, u32)` and a `u8` past the registers, both ways against stock rustc.
3. `tests/support/darwin-packed-named.sh`: the narrow cast control keeps its refusal.

Check: `mise run ci`; the rust-analyzer refusal report of T43.1 with T43.2–T43.5.

Review plan for #83

Test a pair split between x7 and the stack with a trailing byte and aligned word.
Link the stock caller to a native callee and vice versa after integrating #82.
