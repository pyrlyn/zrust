---
status: in progress
priority: P1
complexity: 5
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T52. Compile functions after Cargo is done, and shorten the cold frontend

T47 left two costs between the start of Cargo and the first checked answer of rust-analyzer: code generated for functions nobody has called yet, and the chain of frontends in a build from sources. The owner asked for one reversible experiment on each. Debug stays on zjit alone; release and bench do not change.

Done means: a small program and then rust-analyzer show whether code generation can be put off past the end of Cargo without breaking calls between modules and initialization; the first and the repeated request are both timed, so work moved from the build into the editor is not counted as a gain; the critical path of a build from sources is measured and one experiment on its longest part has a result. Only small changes with a reproduced gain are merged. What does not work is written down with the exact obstacle and the measured upper bound.

Plan:

1. Reproduce the rows of `docs/perf/t47/results.md` on this machine.
2. Deferred code generation behind a flag, for one package: `shim/src/backend.rs`, `src/jit_main.zig`, `src/jit/link.zig`. A small program first, then rust-analyzer.
3. Profile a build from sources (`--timings`, `-Ztime-passes`), then one experiment.
4. At least ten alternating rounds per scenario with `scripts/bench_cold.py`, raw rows in `docs/perf/t52/`.

Check: the A/B rows, the native audit of every row, `zig build test`.
