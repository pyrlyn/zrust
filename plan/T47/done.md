# T47. Done

The work is in T47.1 to T47.3. **The goal of 3 s was not reached here**: the best cold start took 4.35 s at the median
and 4.39 s at the p95. The task asks for a measured limit and the next step in that case, and T52 and T55 took them up.

| Condition | Evidence |
| --- | --- |
| Raw rows, a median and a p95 for each scenario from a script | `mise run bench-cold`, [results](../../docs/perf/t47/results.md): sources 23.84 / 25.13 s, third-party packages prepared 17.26 / 17.69 s, all but the edited package prepared 4.35 / 4.39 s, the ready control 0.52 / 0.55 s |
| Misses after a change of dependencies, features, toolchain and build script inputs | `tests/support/cargo-sets.sh`, part of `zig build test` |
| An LLVM artifact never hits | the same test puts one in place of a stored object |
| A measured lower bound and the change the next step needs | the frontend alone takes 14.1 s from sources and 9.06 s with third-party units in place; below that it must not run over unchanged crates (T52, T55) |
