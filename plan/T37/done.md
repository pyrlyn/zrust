# T37. Measure Cargo workloads against Forge and stock rustc

Merged in [#71](https://github.com/pyrlyn/zrust/pull/71) (`33e95ef`): `scripts/bench_cargo.py` (`mise run bench-cargo`), the report `docs/perf/cargo.md` and
its raw rows in `docs/perf/t37/`, with pinned revisions and checks of edits, execution, unwinding and source locations.
The bottlenecks it found became T38, T39 and T40.1.

The report names what it does not cover. Of that, T40 later measured a large project (rust-analyzer) and T73 Linux.
The synthetic workspace of 128 modules was never run.
