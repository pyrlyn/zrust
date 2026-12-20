# T65. Reuse checked Cargo MIR

[Implementation and tests](https://github.com/pyrlyn/zrust/commit/b47077d4d9b073bef1b5f55be7bebcb286f9570b), [measurement harness](https://github.com/pyrlyn/zrust/commit/79cf1a1c3265963d36669d29a45b12f7b7fc0ca1), [runner guide](../../docs/MIR_RUN.md#reusing-checked-mir) and [results](../../docs/perf/mir-cache.md). This work builds on [T64](https://github.com/pyrlyn/zrust/pull/138) at `7602380`.

The runner now supports `--mir-cache` for library roots. Cargo resolves dependencies on every launch. Only an intact entry matching the actual root invocation, dependency artifacts and compiler-observed source and environment inputs can skip analysis. The runner always checks the graph and binds requested native dependencies before execution. Procedural macros and untracked inputs take the fresh path.

No shared package handled the private shim stream or its evidence. The implementation reuses pinned rustc dep-info, the existing compiler argument parser, frontend fingerprints, file hashes, installation identity, private adapter store and differential harness. The ordinary object cache has neither the checked root graph nor its input record. No new dependency, shim change or default cache policy was needed.

The 26 local runner tests and the T62–T65 rust-analyzer differentials passed. An independent compiler observer confirms the root invocation is absent on a hit. The full suite passed 1,071 steps with 236 tests, and the backend gate passed 32 steps. ZRMIR, ZJIT coverage, backend audit, build, smoke, Zig formatting and Git whitespace checks passed.

All 270 measured launches matched stock Rust byte for byte. Of 90 launches using the MIR cache, 45 skipped root analysis and 45 stored a checked graph. Both real edits changed only U+00A0. The direct parser continued to execute locally promoted code on hits. The [report](../../docs/perf/mir-cache.md#conditions-and-reproduction) records CPU load and the limits on performance comparisons.
