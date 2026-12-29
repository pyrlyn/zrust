# T22.2. The shim's tables hash as rustc's do

Merged in [#34](https://github.com/pyrlyn/zrust/pull/34) (`af878b1`). The tables and caches of `shim/src/encode.rs` are `FxHashMap`s. Hashing took 82 to
102 ms of rustc's own time on `rt_common` and no longer shows in the profile (`docs/BENCH_TOKIO.md`).

Checked then: of the 274 streams of a clean tokio test build, 271 are byte-identical to main's; the other three are
`autocfg` probes with a random name in every build, of equal size. The pull request had no hosted build; the later
builds of main passed on all three systems.
