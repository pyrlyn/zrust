# T22.12. Remove the object files a crate's earlier compilations left behind

Merged in [#49](https://github.com/pyrlyn/zrust/pull/49) (`97433a5`).

After a crate is linked under Cargo, the shim removes the object files of its earlier compilations from the output
directory (`shim/src/stale_objects.rs`, `docs/ZRMIR.md` §9). With the stable Cargo the tokio test build after four
rebuilds of all test targets went from 1,523.9 to 1,405.7 MB, and from 2,397 object files to 2,142
([measurements](../../docs/perf/2026-12-stale-objects.md)).

One criterion is not met, and the owner accepted that: the task asks for rebuild times that are not worse, and the
rebuild of tokio's library went from 0.94 to 0.98 s in the median. Removing its 257 names takes 21 ms of it. The other
rebuilds are within the noise, and with the nightly Cargo there is nothing to remove.

Checked then: `zig build test` removes planted files of both kinds and leaves the others, and a backtrace and an lldb
session read the same after rebuilds. The pull request's hosted build failed on a broken link in
`docs/benchmarks/ZBMK.md`, not its own; with main at `688bacc`, which has the change and the fixed link, it passed on
Linux, macOS and Windows.
