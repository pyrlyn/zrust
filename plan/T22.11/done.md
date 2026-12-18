# T22.11. The settings for a small target directory, measured and written down

Merged in [#48](https://github.com/pyrlyn/zrust/pull/48) (`3faccd4`). Documentation only.

[The guide](../../docs/SMALL_TARGET.md) lists the settings by what each saves, with its cost;
[the note](../../docs/perf/2026-12-small-target.md) has the measurements. Four settings take the tokio test build from
1,088.0 to 531.3 MB after a clean build and from 1,525.3 to 820.2 MB after rebuilds. Only tokio as a shared library
costs time, 0.1 s for a rebuild of the library and 0.3 to 0.5 s with one test.

Checked then: tokio's tests pass the same with and without the settings (1,606 in 190 binaries, `fifo_multiple_writes`
skipped in both), a backtrace names the same functions, and lldb stops at breakpoints by name and by line. Everything
was measured on macOS.

The pull request's hosted build failed on a broken link in `docs/benchmarks/ZBMK.md`, not its own; with main at
`688bacc`, which has the change and the fixed link, it passed on Linux, macOS and Windows.
