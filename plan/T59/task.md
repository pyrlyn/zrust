---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: Claude Code / claude-opus-5-5
---

# T59. Processor slots in a cold build: Cargo jobs and ZJIT threads

A cold strict debug build of rust-analyzer runs up to 16 compilations at a time, and each crate's `zrust-codegen`
takes its extra threads from Cargo's jobserver once, when its code generation starts. The question is whether an
empty target leaves slots idle (a crate that started with one thread keeps one after the others are done) or makes
Cargo, rustc's frontend threads and ZJIT's threads compete for the same cores.

Done means: the supported settings compared on a cold build through the first checked LSP answer, and either a narrow
opt-in change in the code generator's share of the jobserver that wins repeatably, or the measurements and the
prototype kept, with the reason it is not proposed. Release builds, Cargo itself, code generation and the packaging
of rust-analyzer's final library stay as they are (another agent owns that profile, T57).

## Execution plan

1. Measure with what exists: Cargo `-j`, `ZRUST_CODEGEN_THREADS` and `ZRUST_FRONTEND_JOBS`, on a cold build from
   sources, with processor time and the threads each crate's code generator got. A runner of its own
   (`scripts/bench_slots.py`) reuses `bench_lsp.py` and `bench_cold.py` as they are, alternates variants in separate
   directories and refuses to start while another build runs on the machine.
2. If a slot is idle or contended, prototype the narrowest fix in `shim/src/backend.rs` (`codegen_threads`) and
   `src/codegen_main.zig`, behind an environment variable.
3. Test: token accounting, a build that cannot deadlock on macOS's inherited jobserver pipes, strict native audit.
4. Compare baseline and candidate alternately: cold build, launch of the built server to the answer, no-op, body
   edit, API edit. Record raw rows, medians, spread and runs in `docs/perf/t59/`.
