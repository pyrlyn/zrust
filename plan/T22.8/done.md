# T22.8. Reuse codegen units after an edit that changes the partitioning

Merged in [#44](https://github.com/pyrlyn/zrust/pull/44) (`8825542`).

The shim asks for `codegen_unit` of every unit before it asks which to reuse, as rustc's own backends do
(`shim/src/backend.rs`, `docs/ZRMIR.md` §9). After an edit of a function body tokio's library reuses 226 of 256 units,
where it reused none, and its rebuild went from 1.50 to 1.10 s (stock rustc: 1.04 s;
[measurements](../../docs/perf/2026-12-incremental-rebuilds.md)).

`zig build test` expects 13 of 16 units reused in `incremental_edit.rs`; without the fix it is 0. Hosted CI passed on
Linux, macOS and Windows.
