---
status: in progress
priority: P1
complexity: 4
readiness: 90%
agent: Anthropic / claude-opus-5-5
---

# T29. zjit: scalar locals in registers

A same-host comparison of unoptimized builds (Forge's twelve single-file benchmark programs, `-C opt-level=0
-C panic=abort -C debuginfo=0`) put the programs zjit compiles at 2 to 6 times the run time of stock rustc's and of
Forge's unoptimized builds. The cause is the lowering: every MIR local lives in a frame slot, and every use is a load
or a store. zjit's optimizer does not run on a function compiled into an object (`opt.optimize` returns early when
`Func.needsObject`), so nothing takes a loop counter out of memory.

Done when a scalar local that is only read and assigned is kept in a virtual register of its own, with the same
results as before (the run-pass programs, a strict fixture for narrowing, signs, floats, pointers and unwinding,
the generated-program differential run), no unit newly refused, and the run time, compile time, peak RSS and size of
the twelve programs before and after written down.

## Execution plan

1. `src/codegen/zjit/body.zig`: `registerLocals` finds the locals of a type one register holds that nothing borrows,
   reaches into, drops or transmutes into, that a cleanup block does not name, in a function that does not call
   `catch_unwind` (its landing pad goes back into the body, and zjit lets no register live into a pad).
2. `Addr.Base.held`: `loadScalar` copies the register, `storeScalar` narrows and extends into it the way a store and a
   load would; `based` on one is an internal error, so any other access shows up in the tests.
3. Arguments passed in one register of their kind and a result returned in one register are kept too.
4. `tests/run-pass/register_locals.rs` (`zjit: strict`); `docs/ZJIT.md`.
5. Check: `mise run ci`; the differential run of `scripts/difftest.py` (pull request #58) before and after; the
   head-to-head at `-C opt-level=0` against stock rustc and Forge on one host, raw data under `docs/perf/data/t29/`.
