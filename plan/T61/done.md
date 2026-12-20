# T61. Checked MIR launch and synchronous promotion

[Implementation](https://github.com/pyrlyn/zrust/commit/566d56d), [runner guide](../../docs/MIR_RUN.md), [measurement report and data](../../docs/perf/mir-run.md). The base was `caa205cc86942d87a6fd0f23d77e49ce931b2b69`.

At intake the open drafts all listed the repository owner as author. The branch and task records distinguished the work. [#117](https://github.com/pyrlyn/zrust/pull/117) covered T55 dependent reuse. [#129](https://github.com/pyrlyn/zrust/pull/129) covered T57 cold starts and [#130](https://github.com/pyrlyn/zrust/pull/130) T58 leaf edits. [#131](https://github.com/pyrlyn/zrust/pull/131) covered parallel streaming and JIT linking. [#132](https://github.com/pyrlyn/zrust/pull/132) covered dependent reuse. [#125](https://github.com/pyrlyn/zrust/pull/125) tracked Cargo timings and [#127](https://github.com/pyrlyn/zrust/pull/127) releases. This branch adds an isolated tool and a separate harness. It changes no scheduler, invalidation rules, cache or linker.

The shared package inventory contained no Zig MIR executor. The experiment reuses ZRMIR encoding, validation, scalar decoding, the backend's unit and body lowering, ZJIT executable memory, toolchain lookup, native auditing, phase parsing and benchmark rotation. No dependency was added.

On macOS arm64, 11 runner E2Es passed, including real return events and a real mapping refusal. The existing strict selection, Cargo JIT and linker steps passed (32/32 build steps). ZRMIR, ZJIT coverage, backend audit tests, all 18 provider fixtures and smoke checks passed. The shim had 18 passing nextest tests and one ignored. Clippy completed with 12 warnings in existing code. Zig formatting passed. The pinned rustfmt reports pre-existing differences across the shim. Comparing the proposed formatting edits with the base showed no new lines needing formatting. The full cross-platform suite was not run.

Seven complete rounds per workload passed the CPU guard. An eighth attempt was excluded. The raw data includes rejected groups. Keep the runner opt-in and keep compilation synchronous for this subset.
