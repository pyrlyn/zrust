---
status: in progress
priority: P1
complexity: 4
readiness: 60%
agent: Anthropic / claude-opus-5-5
---

# T32. zjit: lower `#[inline(always)]` callees in place

LLVM runs its `AlwaysInliner` at every optimization level, so stock rustc's unoptimized builds call no
`#[inline(always)]` function: not `<u64 as PartialOrd>::lt` in a sort, not `wrapping_add` in a hash. rustc gives
such a callee a copy in the unit of each caller even at opt-level 0, for LLVM to inline. zjit called each one. rustc's
own MIR inliner does not help here: it runs before monomorphization, where `T::lt` in `core`'s generic sort is not yet
a function it can see.

Done when zjit lowers the body of an `#[inline(always)]` callee that the unit defines in place of the call, with the
same results (the run-pass programs, a strict fixture over results, arguments, closures, recursion and unwinding
through the caller's cleanup, the differential run), no unit newly refused, and the run time, compile time, peak RSS
and size of Forge's twelve programs before and after written down.

## Execution plan

1. `src/codegen/zjit.zig`: `Unit.bodies`, the function of the unit by symbol.
2. `src/codegen/zjit/body.zig`: `inlinable` picks the callee (marked `always` or `force`, no `optnone`, no target
   features, no caller location, no cleanup blocks or `catch_unwind`, not recursive, at most `inline_depth_max` deep
   and `inline_statements_max` statements). `lowerInlined` lowers it in a `Frame`: its own locals (`registerLocals`
   on its body), its blocks under labels of their own (`blockRef`), `return` writing the call's destination,
   unwinding out of it doing what unwinding out of the call did (`unwindingOut`), its instructions at the position of
   the call (`locate`).
3. `tests/run-pass/inline_always.rs` (`zjit: strict`, debug info on); `docs/ZJIT.md`.
4. Check: `mise run test`; `scripts/difftest.py` (pull request #58) seeds 2 and 3; `docs/perf/data/t29/measure.py`
   against T31, raw data under `docs/perf/data/t32/`.
