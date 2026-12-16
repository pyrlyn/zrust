# T54. Native test launchers

Commit 5bcce96519a2df4b961a9985cfbda7cc2d64bfc8 adds the opt-in
`--zrust-compact-tests` layout on Apple Silicon. It reuses the driver,
JIT linker, manifest and native runner. No new dependency is needed.

The [measurements](../../docs/perf/t54/results.md) include three pairs
of clean builds and edit cycles, live backend audits and retained sessions.
Checked source and function breakpoints, stepping, panic traces and the
Tokio test selection. The fixture also exercises an edited dependency
and a release build.

This closes the launcher work only. T24 remains open. Even the retained
dependency graphs alone exceed 200 MB after edits. No packing or change
to the incremental policy is part of this work.
