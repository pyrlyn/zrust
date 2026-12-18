# T22.10. Link executables without exported symbols on macOS

Merged in [#46](https://github.com/pyrlyn/zrust/pull/46) (`b6fcb9b`).

The driver links an executable for an Apple target with `-no_exported_symbols` where the command line shows that it may
(`src/executable_exports.zig`); `-Zexport-executable-symbols` keeps the exports. The tokio test build's target directory
went from 1,133.6 to 1,088.0 MB, in the same time ([measurements](../../docs/perf/2026-12-executable-exports.md)).

Checked then: tokio's tests pass as before (1,606 in 190 binaries, `fifo_multiple_writes` skipped in both builds), and a
backtrace names its functions. Checked when closing: an executable exports nothing and runs, and exports its function
with the flag. The pull request's hosted build failed on a broken link in `docs/benchmarks/ZBMK.md`, not its own; with
main at `688bacc`, which has the change and the fixed link, it passed on Linux, macOS and Windows.
