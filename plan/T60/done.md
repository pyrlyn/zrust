# T60 closing report

Dropped without a change to the compiler: no duplicated work was found that this task could remove where it is
allowed to change things.

- Profiled the rust-analyzer library's compilation after the body edit of `bench_lsp.py`: rustc's passes and
  millisecond samples of its compiler thread, grouped by area.
- The shim's own repeated work (links and opens of the 256 objects, upstream generic lists, encoding) sits in
  `shim/src/backend.rs` and `shim/src/early_metadata.rs`, which the other agent's open pull requests change; they were
  left alone.
- Tested one hypothesis in a scratch copy of the shim, never in the repository: skip relinking a reused object that
  already is the cached file. It never applies, because rustc names every compilation's objects anew; twelve alternated
  rebuilds and a timed reuse loop showed no change. Dropped.
- Added `tests/support/edit-kinds.sh` (body, new public item, generic, inline, constant and macro edits, and their
  reversal, in one strict debug Cargo target), `scripts/bench_rebuild.py` and `scripts/sample_areas.py` with tests.

Report and data: `docs/perf/t60/results.md`. Pull request: the draft from branch `t60-edited-crate`.

Checked with `python3 -B -m unittest test_bench_rebuild` (in `scripts/`), `python3 -B -m unittest tests/support/docs.py
-k local_links`, `sh tests/support/edit-kinds.sh` against the base and the candidate installs, and the marker check of
every rust-analyzer rebuild.
