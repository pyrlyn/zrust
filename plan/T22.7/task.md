---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.7. Target directory size: where the bytes of a tokio test build go, and what brings it to 200 MB

The creator set a goal: the `target` directory of the tokio test build (`cargo test -p tokio --features full --lib
--tests --no-run`, the benchmark of `docs/BENCH_TOKIO.md`) takes at most 200 MB with debug information and incremental
compilation on. It takes about 1.9 GB with zrust today, and 2.3 GB with stock rustc.

This task is the research, read-only for the code: it changes no behavior. Done means a report in `docs/perf/` that
says, with measurements:

- what every megabyte of the directory is, and which program writes it (zrust, rustc, the linker, cargo);
- what each lever saves, measured where it can be tried without changing code, estimated and marked as an estimate
  where it cannot;
- whether 200 MB is reachable, by what combination, and what each part costs in build time and in what the build can
  still do (debugging, incremental rebuilds);
- candidates in priority order, for the creator to pick from. Nothing is implemented until the creator picks.

Check: the report's figures are reproducible with the commands it gives, on the pinned toolchain.

## Execution plan

1. Baseline: the tokio test build with zrust and with stock rustc, `CARGO_INCREMENTAL=1` and `0`, in fresh target
   directories; sizes with hard links counted once.
2. Breakdown by kind of file and by owner; inside the Mach-O files by segment, section and link-edit table (symbol
   table, string table, debug map), summed over all executables and over all object files.
3. Levers tried by flags and environment only (no code changes): debug information level and `split-debuginfo`,
   symbol mangling, codegen units, dynamic linking of the standard library, metadata embedded in `.rlib` files, linker
   options, compression of rustc's incremental files, file system compression.
4. Levers that need code (in zrust, zjit, rustc or cargo): estimate the saving from the breakdown, mark it as an
   estimate, say where the change would live.
5. Write `docs/perf/2026-12-target-size.md`; link it from `docs/BENCH_TOKIO.md`; add the unapproved ideas to `ideas.md`.

Files: `docs/perf/2026-12-target-size.md` (new), `scripts/target_size.py` (new, the measurements of the report),
`docs/BENCH_TOKIO.md`, `ideas.md`, this task.
