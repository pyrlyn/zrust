# Roadmap

Approved work that is not in `plan/` yet. Phases and their exit criteria are defined in [`docs/AGENT_PROMPT.md`](docs/AGENT_PROMPT.md) §9.

## Project goal

Owner-set targets for debug builds, independent of project size (small, large, any):

- cold debug builds **10× faster** than stock Rust (the pinned nightly with LLVM, same sources and profile);
- incremental rebuilds **under 100 ms**.

Work below is judged by how far it moves these two numbers. Each change is benchmarked before and after: cold debug
build time and incremental rebuild time, on a small and on a large project (e.g. `mise run bench-cargo` with
`--cases cli rust-analyzer --profiles debug`), with the numbers in its pull request.

## Approved work

- **Phase A8 — crates and performance.** The crates are in [T49](plan/T49/task.md) (tokio builds and passes its tests since T17, `docs/BENCH_TOKIO.md`). Incremental rustc work products, the LLVM object cache and jobserver-derived codegen threads are already on main.
- **A binary encoding of ZRMIR.** Built: since T22.4 a build streams units in the binary form
  ([`docs/ZRMIR.md`](docs/ZRMIR.md) §1.3), and JSON is only what files and `--check` use. What encoding still costs is
  in [`docs/perf/2026-12-research.md`](docs/perf/2026-12-research.md). The owner decides whether anything is left here.
- **More of the unoptimized build on zjit** (T18, T20 and T25). [`docs/ZJIT.md`](docs/ZJIT.md) lists what zjit still
  refuses and leaves to LLVM.

The owner-approved complete native backend continuation is tracked in [T25](plan/T25/task.md). Generic
incremental graph/query-cache storage optimization is a separate Cargo Slim project.
