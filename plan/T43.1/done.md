# T43.1. Done

- `scripts/zjit_coverage.py` reports the crate of each unit, the crates with a unit on LLVM, and, for each reason,
  the crates it appears in and the crates it alone keeps from zjit. Tested in `scripts/test_zjit_coverage.py`.
- `docs/perf/2026-12-t43-refusals.md` is the refusal report of the two builds, made with ZRust at 672da25:
  - Tokio 0dfdc6a: 1031 of 1031 units on zjit.
  - rust-analyzer ab4c80c: 67 refused units out of 872, not counting the 36 units of the 8 opt-level packages.
  - It also gives the state after T43.2–T43.4: 34 refused units.
- The raw summaries are in `docs/perf/data/t43/`.

Checked with `python3 -m unittest discover -s scripts -p test_zjit_coverage.py` (7 tests, OK). Every number in the
report comes from the committed summaries.
