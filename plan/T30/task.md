---
status: in progress
priority: P1
complexity: 4
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T30. zjit: branch on comparisons, and checked arithmetic in registers

After T29 the machine code of a counting loop built by zjit still makes every comparison into a 0 or 1 through a
branch diamond and then compares that with 0, and stores the result and overflow flag of every checked `+`, `-` and
`*` in a frame slot, loads the flag, and branches on it. Under overflow checks that is every arithmetic step of an
unoptimized build.

Done when a block that ends in a `switchInt` or `assert` on a comparison only it reads branches on the comparison,
the pair a checked operator writes is two registers when it is only read field by field, its flag is never stored
when only the `assert` after it reads it, results are unchanged (run-pass programs, a strict fixture for every
condition code and overflow case, the generated-program differential run), no unit is newly refused, and the numbers
before and after are written down.

## Execution plan

1. `checkedOp` returns the overflow as a `Condition`, not a boolean; `saturating` branches on it.
2. `Addr.Base.held_pair`: `registerLocals` keeps a scalar pair that only a checked operator writes and only field
   reads read; `halfOf` maps the address of each half to its register.
3. `fusible`: the last statement and the terminator of a block, with the use counts of `Uses`. The statement leaves
   its `Condition` in `Body.fused`, and `switchInt` and `assert` branch on it.
4. `tests/run-pass/fused_branches.rs` (`zjit: strict`, overflow checks on), `docs/ZJIT.md`.
5. Check: `mise run test`; `scripts/difftest.py` (pull request #58) seeds 2 and 3; the head-to-head of
   `docs/perf/data/t29/measure.py` built against T29, stock rustc and Forge.
