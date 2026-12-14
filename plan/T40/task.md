---
status: in progress
priority: P1
complexity: 4
readiness: 20%
agent: Anthropic / claude-opus-5-5
---

# T40. Close the gap to Forge on debug builds

Forge v0.2.0 and ZRust are each within noise of their own stock LLVM on the small CLI and medium workspace
fixtures, and neither shares a frontend with the other, so neither can be ranked first. The profile of a body edit
found where ZRust spends more than stock LLVM: a warm auto fallback hit loads LLVM only for its cache salt, a native
hit hashes the executable, and `codegen_crate` waits for `zrust-codegen` while rustc's LLVM overlaps dependency-graph
serialization. Done means each confirmed cost is removed or measured as not removable, and a large external workspace
is benchmarked against Forge and Cargo with stock LLVM.

Execution plan:

1. T40.1: remember cache salts under file stamps, so a warm fallback hit loads no LLVM (`src/object_cache.zig`,
   `src/codegen_main.zig`, `src/codegen/llvm_library.zig`).
2. T40.2: take the wait for `zrust-codegen` out of `codegen_crate` without losing type names in its reports
   (`shim/src/backend.rs`).
3. Benchmark rust-analyzer at tag `2026-12-07` (ab4c80c) with `scripts/bench_cargo.py`: clean, no-op, leaf body
   edit, public API edit, second worktree, with and without the object cache, at least 5 alternating rounds and 20
   for the debug body edit.

Check: each subtask's A/B in `docs/perf/t40/`, and `mise run ci` green.

Review plan for #75

Verify that ignored files and hidden worktree edits cannot enter the benchmark.
Run the pinned external case, then check version and LSP responses separately.
