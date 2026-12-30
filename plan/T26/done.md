# T26. Differential tests of the code generators on generated programs

Merged in [#58](https://github.com/pyrlyn/zrust/pull/58) (`103380c`): the generator, runner and minimizer in `scripts/difftest.py`,
`ZRUST_VERIFY_IR=each`, and `docs/DIFFTEST.md`, which also lists the checks that existed before. Seed 1 with 12
programs is part of `mise run smoke` in CI.

700 generated programs ended without a mismatch ([report](../../docs/perf/2026-12-t26-difftest.md)). The two compiler
bugs it found have fixtures: `tests/run-pass/const_index_out_of_bounds.rs` and `tests/run-pass/wide_ops.rs`. The
upstream suite of the plan's last step was not run for this change; T56 later brought its runner to main and a subset
to CI.
