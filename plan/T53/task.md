---
status: in progress
priority: P1
complexity: 3
readiness: 100%
agent: Anthropic / claude-fable-5-2
---

# T53. Pass C structs the way rustc does in strict mode

After T49, 26 of 1000 generated programs (difftest seeds 2 to 4) are refused in strict mode. 17 are about a C struct
passed in registers: one of floats ("registers of mixed kinds", 8), and one of two words beside a packed stack argument
("an unproven cast layout", 9). The other 9 return a pair with a float beside an opaque vector, which the verifier of
`pyrlyn/zjit` refuses.

Comparing the layouts with stock rustc showed a wrong result too: a struct of two words that finds only `x7` left was
split between the register and the stack. AAPCS64 and rustc put it on the stack whole, so a call between zjit's code and
anything LLVM or Clang compiled read other values. difftest could not see it: there zjit compiles both sides.

Done when the 17 programs compile in strict mode with the results of stock rustc, the split is gone, calls in both
directions are checked against stock rustc and Clang, and the 9 others are fixed or have a task of their own.

## Plan

1. `src/codegen/zjit/body.zig`: a cast to floats travels in floating-point registers; a cast to several registers stays
   whole; words and floats get their stack layout. A result in three or four registers stays refused.
2. `tests/support/aggregate_abi_*.rs` against stock rustc, `darwin-packed-named.sh` against Clang, and a run of random
   signatures over both compilers.
3. `mise run ci`, difftest seeds 2 to 4, the pull request.
4. The 9 vector refusals: a change in `pyrlyn/zjit` and a new pin, each with the owner's approval.
