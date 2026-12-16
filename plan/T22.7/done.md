# T22.7. Target directory size: where the bytes of a tokio test build go, and what brings it to 200 MB

Merged in [#43](https://github.com/pyrlyn/zrust/pull/43) (`66971bf`). Research only.

[The report](../../docs/perf/2026-12-target-size.md) says what each part of the 1,896 MB is and who writes it, what each
setting saves (measured) and each change of code would (estimated), and lists six candidates by priority.
`scripts/target_size.py` takes the sizes. The answer for the goal: 200 MB is out of reach with rustc's incremental cache
on, and settings with the cache off stop at 518 MB.

The goal itself is not met by this task; it is [T24](../T24/task.md). Candidates 1 and 2 became T22.11 and T22.10.
The report names what it left unchecked, and T22.11 checked the rebuild times, backtraces and debugger sessions.

The pull request's hosted build failed on a broken link in `docs/benchmarks/ZBMK.md`, not its own; with main at
`688bacc`, which has the change and the fixed link, it passed on Linux, macOS and Windows.
