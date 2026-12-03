---
status: in progress
priority: P2
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.11. The settings for a small target directory, measured and written down

T22.7 found that most of what stands between the tokio test build and a small target directory is not in zrust's code: it is settings of Cargo and rustc, and one line in the manifest of the library under test. T22.7 measured each on a clean build only, before T22.9 (rustc's incremental data only for large crates) and T22.10 (no exported symbols). What the settings cost in rebuild time, whether tests pass, and what a backtrace and a debugger show under them, it left unchecked. Nobody can use the settings yet: they are in a research note, not in a guide.

Done means: a guide in the repository says which settings to use, in the order of what each saves, with what each costs; and a note records the measurements behind it on the build that has T22.8, T22.9 and T22.10.

Check: for the tokio test build, each setting added to the one before it has its target directory by kind of file, its clean build time and its rebuild times (the library; the library and one test; all test targets), measured with the variants alternating, median of 3 or more; the directory is measured after the clean build and after rebuilds; with all settings together tokio's tests pass as they do without them, a panic backtrace names its functions, and a debugger session stops at a breakpoint by name and shows the source line.

## Execution plan

1. A scratch script (outside the repository) on the lines of T22.9's: variants are sets of environment variables, the Cargo to run and the tokio copy to build; clean builds alternate, sizes come from `scripts/target_size.py` (T22.7).
2. Measure: baseline, then the Cargo of the same nightly, legacy mangling, the standard library as a shared library, tokio as a shared library, no local symbols in linked files, sixteen codegen units, each on top of the one before.
3. Check the combined build: tokio's tests, a panic backtrace, a debugger session.
4. `docs/SMALL_TARGET.md`, the guide; `docs/perf/2026-12-small-target.md`, the measurements; a pointer in `README.md`.

No code of zrust changes. The branch is on top of T22.10's, because the guide describes a build that has T22.9 and T22.10.
