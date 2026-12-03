---
status: in progress
priority: P1
complexity: 3
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.9. Keep rustc's incremental cache only for the crates it pays for

Cargo passes `-C incremental` to every crate of the workspace. In the tokio test build that is 193 crates: rustc's incremental data is 724 MB of a 1,896 MB target directory, 457 MB of it for some 189 small test crates whose rebuild is no faster with it, and a clean build takes 19.6 s with it against 13.4 s without. The rebuild of the few large crates (the library, its unit tests, the largest test files) does depend on it: without it the library's rebuild after an edit goes from about 1.1 s to about 1.9 s.

Done means: the driver decides for each crate whether rustc compiles it incrementally, from the size the shim recorded when it last compiled the crate; a crate under the threshold, or one never compiled, is compiled without `-C incremental`. `ZRUST_INCREMENTAL` chooses: `auto` (the default), `always` (what the command line says, as before), `never`. The threshold is a named constant, chosen from measurements of the tokio crates and written down with them.

Check: `zig build test` passes with new tests (a small crate loses `-C incremental`, a large one keeps it on its second compilation, `always` and `never` do what they say, an unknown value is refused); and on the tokio test build the size of the target directory, the clean build and the rebuilds after an edit (library, library with one test, all test targets) are measured against `ZRUST_INCREMENTAL=always`, alternating, median of 3.

## Execution plan

1. `shim/src/backend.rs`: when the driver names a file (`ZRUST_CRATE_SIZE_FILE`), write the crate's size there: the sum of rustc's own size estimates of its codegen units, plus a fixed size for each body of the crate (step 3 found the estimate alone to miss crates whose cost is in the frontend). A file that cannot be written is a warning.
2. `src/incremental.zig`: read the command line (`--crate-name`, `-C incremental`, `-C metadata`, `--emit`), decide, and give the arguments rustc gets; unit tests with it. `src/main.zig`: call it in `runRustc` and pass the file's path to the shim, which says what was decided under `ZRUST_CACHE_VERBOSE`.
3. Measure every crate of the tokio test build: recorded size, bytes of rustc's incremental data, rebuild time with and without `-C incremental`. Choose the threshold from that.
4. `build.zig`: end-to-end tests of the choice; the existing tests of reuse under `-C incremental` name no crate and keep what the command line says.
5. Measure tokio as the check says; `docs/perf/2026-12-incremental-choice.md`, `docs/ZRMIR.md`, `README.md`, the driver's usage text.

Out of scope: the object cache inside the target directory in place of rustc's incremental data for the small crates (it bought no wall time when measured), and removing incremental data a target directory already holds for crates that no longer use it.
