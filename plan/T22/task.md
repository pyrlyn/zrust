---
status: in progress
priority: P1
complexity: 4
readiness: 30%
agent: Claude Code / claude-fable-5-2
---

# T22. Compile speed and memory: where the time goes after #29 and #30, and what to do next

#29 and #30 took the cheap wins. This task measures what is left in both halves (the shim and the code generator) on
tokio's test build, writes the findings down, and turns the best candidates into pull requests of their own.

1. Reproduce the numbers of `docs/BENCH_TOKIO.md` on `main` with the same method.
2. Profile the shim and the code generator, measure what the stream is made of and where the memory peaks.
3. Write `docs/perf/2026-12-research.md`: method, baseline, hot spots with evidence, candidates by gain, risk and
   effort.
4. Implement the candidates in that order as subtasks (`T22.1`, `T22.2`, ...), one branch and one pull request each,
   every one with a before/after table, a byte comparison of the object files with `main` and the full test suite.

Done means: the report is merged, and every candidate taken has its own pull request with measurements; the ones not
taken are listed in the report with what they need.

## Execution plan

- Research: build `main`, capture the 274 streams of tokio's test build, replay `rt_common` (rustc and the code
  generator apart), sample both at 1 ms, count the stream's bytes by kind, poll the memory of both processes.
- Report: `docs/perf/2026-12-research.md`, this file. No code changes in this pull request.
- Subtasks: each adds its own `plan/T22.<n>/` in its own pull request.

Check: `zig build test` is green on every pull request, and the report's numbers are reproducible with the commands
it names.
