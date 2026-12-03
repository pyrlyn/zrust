---
status: in progress
priority: P2
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.10. Link executables without exported symbols on macOS

On macOS the linker exports every global symbol of an executable, and rustc leaves it so: an executable's exports are a table nothing reads unless the program looks its own symbols up at run time or loads plug-ins that link back to it. In the tokio test build that table is 45 MB over 194 executables (T22.7 measured the same with stock rustc). Linux executables export nothing by default.

Done means: the driver has an executable for an Apple target linked with `-no_exported_symbols`, where it can tell that the compilation links an executable with the target's default linker and that the command line asks for no exports. `-Zexport-executable-symbols`, rustc's own way to ask for an executable's exports, keeps them.

Check: `zig build test` passes with new tests (unit tests of the rule; on macOS an executable built by the driver has no exported symbol, runs, and keeps its exports under `-Zexport-executable-symbols`); the tokio test build's target directory, clean build time and a rebuild are measured before and after, alternating, median of 3; a tokio test binary runs and passes, and a panic backtrace still names the functions.

## Execution plan

1. `src/rustc_args.zig`: the reading of rustc's options that `src/incremental.zig` has (T22.9), moved out so that both rules read a command line the same way; `--crate-type`, `--target` and `-Z` added. A commit of its own.
2. `src/executable_exports.zig`: the rule, pure, with unit tests. `src/main.zig`: apply it in `runRustc` after the choice of incremental compilation.
3. `build.zig`: the unit tests, and on macOS the end-to-end tests. `scripts/ci-windows.sh`: the stand-alone unit tests.
4. Measure tokio as the check says; `docs/perf/2026-12-executable-exports.md`, `docs/ZRMIR.md`, `README.md`.

The branch is on top of T22.9's, whose option reader it reuses.
