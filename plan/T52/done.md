# Done

Merged in [pyrlyn/zrust#110](https://github.com/pyrlyn/zrust/pull/110):

- A strict debug library writes its metadata before its functions are collected. The list of the generic functions it
  has compiled follows in a file beside it, and crates above wait for that file only at their own collection.
- A prepared Cargo set keeps rustc's incremental session of the package the build makes a program of.

Measured on rust-analyzer, at least ten alternating rounds per scenario, zjit alone in every row
(`docs/perf/t52/results.md`). Medians: from sources 22.81 to 20.14 s on a quiet machine and 26.19 to 24.66 s on a busy
one, third-party packages ready 16.37 to 14.05 s, every package but the edited one ready 4.35 to 3.11 s on the rebased
branch and 4.33 to 2.96 s before it. Edits in place stay as they were. The goal of 3 s is on the line with ready
dependencies and far away from sources.

Not merged:

- Functions compiled at their first call. The interception works in a small program and in rust-analyzer, which calls
  5.9 % of its functions up to the first answer. The generation needs a compiler that outlives its Cargo unit, and the
  kept session gives nearly all of the bound of 1.3 s without one. The tracer is kept as `first-calls.patch`.
- Analysis on demand. Only the minimal prototype is described, and `ideas.md` has the entry.

Checked: `mise run ci` on the final code, with the new `test-generics-list` step, and the CI of the pull request.
