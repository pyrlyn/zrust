---
status: in progress
priority: P2
complexity: 3
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T50. Pass 128-bit integers on the stack in zjit

Part of "more of the unoptimized build on zjit" in [`roadmap.md`](../../roadmap.md). After a vector beside an indirect
result, which needs a change in `pyrlyn/zjit`, the next reasons for a strict refusal in the generated programs of
`scripts/difftest.py` (seeds 2, 3 and 4) are a 128-bit integer on the stack (66 programs of 1,000), a pair of one and a
float (26) and a pair with one on the stack (17).

Done when Apple's AArch64 passes all three as stock rustc does, in both directions, and the three seeds show no such
refusal and no wrong result. Other targets keep the refusals: nothing here has checked them.

## Plan

1. `src/codegen/zjit/body.zig`: zjit has no 16-byte integer argument, so the register left over and the gap before an
   aligned value are passed as words that mean nothing, on both sides of a call.
2. `tests/support/wide-pair-abi.sh`: the new signatures against objects of stock rustc.
3. The three seeds and `mise run ci`.
