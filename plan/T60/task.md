---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: Claude Code / claude-opus-5-5
---

# T60. Less work inside the recompiled crate after a body edit

After an edit of an ordinary function body, the edited crate is compiled again. This task looks inside that one
compilation, not at which crates are compiled: repeated computations, inputs read or parsed twice, and intermediate
data materialized that nothing reads.

Done means: one confirmed duplication removed or one operation deferred to its first use, with the rebuilt program
showing the edit, and API, generic or inline, constant and macro edits still building and behaving as before. The
invalidation rules, interface metadata, cross-build cache keys and the compilation of dependent crates stay as they
are (dependent-crate reuse is another agent's T58 and #117).

## Execution plan

1. Profile the edited crate's compilation in the rust-analyzer body edit of `bench_lsp.py`: rustc's passes, the shim's
   encoding and the code generator, with timestamps and samples of the processes.
2. Rank what is repeated or materialized for nothing within the one run, and pick one with a measurable share.
3. Implement it in the shim or the code generator, keeping outputs byte for byte where they should not change.
4. Test the edit kinds above with a small Cargo fixture and the rust-analyzer edits, and compare baseline and
   candidate alternately with `bench_lsp.py`. Record raw rows, medians, spread and runs in `docs/perf/t60/`.
