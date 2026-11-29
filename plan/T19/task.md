---
status: done
priority: P1
complexity: 2
readiness: 100%
agent: Grok Bot
---

# T19. Quick build-speed fixes from the profile of the tokio build

A profile of ZRust's tokio test build (34.2 s, T17) found work every compilation does that it does not need, or does
worse than it could. Fix the cheap part of it without changing what is compiled:

1. `zrust-codegen` reads `magic` and `version` from the start of a canonical file instead of scanning the whole
   file for them first, and only `--check` (with it every dump test and CI) proves a file canonical.
2. LLVM's verifier is off in builds, on in the tests and with `ZRUST_VERIFY_IR=1`.
3. The shim caches the names of types and the `FnAbi` of instances for the whole crate.
4. (Not part of this task: a binary ZRMIR, incremental work products.)
5. The shim takes rustc's jobserver tokens and passes `--threads N` to `zrust-codegen`; kept only if a measurement
   says it helps.
6. The driver starts the pinned rustc by path instead of through `rustup run`, replaces itself with it instead of
   waiting, and `zig-out/bin/zrust-rustc` replaces the shell script `scripts/zrust-rustc`; toolchain selection stays
   as it was.

Also: `docs/BENCH_TOKIO.md` named the wrong number of cores (16, 12P+4E, not 10).

Done means one commit per item, each with tests and English docs, `zig build test` green, and a before/after run of
`scripts/bench_tokio.py` (median of three, all 1,607 tests passing).

## Execution plan

1. Measure each item alone where it can be (`zrust-codegen` on the kept ZRMIR of `rt_common`, the shim with a code
   generator that does nothing), then the whole build with the benchmark, against a build of `main`
   (`--base`, the variant `zrust-base`).
2. Item 5 is measured with `ZRUST_CODEGEN_THREADS` (the variant `zrust-cores`: a thread per core, as before) against
   the jobserver.
