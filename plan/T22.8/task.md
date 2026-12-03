---
status: in progress
priority: P1
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.8. Reuse codegen units after an edit that changes the partitioning

Under `-C incremental` the shim takes the object of every codegen unit rustc finds unchanged from the previous session. After an edit that changes how the crate is split into units in any way (a function gains or loses a call, a function is added, an instance appears) it reused none: tokio's library, 256 units, was encoded and compiled whole after a one-line edit of a function body, where stock rustc compiles the few units the edit reaches. Only edits that leave the partitioning as it was (a constant, a comment, whitespace) kept the other units.

The cause: a unit's task reads the query `codegen_unit`, whose key is the unit's name, so rustc cannot run it again from the dependency node alone. When the partitioning has changed, that leaves the node of every unit unsettled, and rustc counts each as changed. rustc's own backends ask for `codegen_unit` of every unit before they ask which units to reuse; the shim did not.

Done means: after such an edit the shim reuses the units stock rustc reuses, a test in `zig build test` fails without the fix, and the rebuild of tokio after an edit of a function body is measured before and after.

Check: `zig build test` passes with the new test (`incremental_edit.rs`: 13 of 16 units reused after the edit; 0 of 16 without the fix), and the tokio rebuild after a body edit reports the reused units and its time against main, alternating, median of 3.

## Execution plan

1. `shim/src/backend.rs`: ask for `codegen_unit` of every unit before `determine_cgu_reuse`, as `rustc_codegen_ssa::base::codegen_crate` does.
2. `tests/run-pass/incremental_edit.rs` and `addIncrementalEditTest` in `build.zig`: compile, compile again with `--cfg edited` in the same incremental directory, expect the reuse line and the edited program's output.
3. Measure on tokio (`cargo build -p tokio --features full`, and the library with one integration test) after a body edit: reused units and time, main against this.
4. Docs: `docs/ZRMIR.md` §9, `docs/perf/2026-12-incremental-rebuilds.md` with the measurements and where the rest of a rebuild's time goes.

Out of scope: replacing rustc's incremental cache by the object cache, and anything else that changes what a build keeps in the target directory.
