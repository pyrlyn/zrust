---
status: in progress
priority: P0
complexity: 2
readiness: 30%
agent: Anthropic / claude-opus-5-5
---

# T43.1. Refusal report of strict debug builds

Part of T43. Before zjit learns new constructs, the list of what it refuses in the two target builds says which
construct to take first. Done means `docs/perf/2026-12-t43-refusals.md` lists every refusal of a debug build of
Tokio's test targets and of rust-analyzer, grouped by construct, with the units and crates each blocks, and the
commands that produced it.

Execution plan:

1. `scripts/zjit_coverage.py`: the crate of each unit (the first part of its file name), the crates with a unit on
   LLVM, and for each reason the crates it is found in and those it alone keeps from zjit. Unit test in
   `scripts/test_zjit_coverage.py`.
2. Build ZRust at #77's head (the compiler that builds rust-analyzer), then, each from an empty target directory:
   - Tokio 0dfdc6ac: `cargo test -p tokio --features full --lib --tests --no-run`;
   - rust-analyzer ab4c80c: `cargo build -p rust-analyzer --bin rust-analyzer`;
   with `RUSTC=zig-out/bin/zrust-rustc`, `ZRUST_ZJIT_VERBOSE=2`, `ZRUST_BACKEND_AUDIT=1`, `CARGO_INCREMENTAL=0`.
3. One `ZRUST_BACKEND=zjit --keep-going` build of each, for what `auto` does not print (build scripts, proc macros,
   LLVM helper objects).
4. Write the report with the raw summaries under `docs/perf/data/t43/`.

Check: `python3 -m unittest discover -s scripts -p test_zjit_coverage.py`; the report's numbers come from the committed summaries.

Review plan for #84

Exercise repeated units, Windows paths and partial refusal logs in the coverage fixtures.
Check the observations against backend audit totals and run the coverage suite and local CI.
