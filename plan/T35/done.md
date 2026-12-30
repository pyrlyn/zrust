# T35. Compile the SIMD arithmetic zjit still handed to LLVM

Merged in [#68](https://github.com/pyrlyn/zrust/pull/68) (`b19d332`). `tests/run-pass/simd_float.rs` and `tests/run-pass/simd_lanes.rs` are `zjit: strict`,
and `scripts/bench_backend_audit.py` expects the float program to be native. A funnel shift is still refused, which
`tests/zjit-refusals/simd_funnel.rs` checks. The audit is in the
[report](../../docs/perf/2026-12-t35-simd-float.md). Hosted CI passed.
