# T22.9. Keep rustc's incremental cache only for the crates it pays for

Merged in [#45](https://github.com/pyrlyn/zrust/pull/45) (`9a873fb`).

The driver passes `-C incremental` on only for a crate the shim has recorded as large (`src/incremental.zig`);
`ZRUST_INCREMENTAL` chooses `auto`, `always` or `never`. For the tokio test build the target directory went from 1,843
to 1,090 MiB and the clean build from 17.0 to 13.2 s, with the same rebuild times
([measurements and the threshold](../../docs/perf/2026-12-incremental-choice.md)). The first rebuild of a large crate
after a clean build is slower, once: 2.45 s for tokio's library, 1.31 s before.

`zrust cargo`, which came later, sets `always` unless the user chose a mode, so `auto` is the default of the driver
under plain Cargo.

Checked then: `zig build test` with the tests of the choice. The pull request's hosted build failed on a broken link in
`docs/benchmarks/ZBMK.md`, not its own; with main at `688bacc`, which has the change and the fixed link, it passed on
Linux, macOS and Windows.
