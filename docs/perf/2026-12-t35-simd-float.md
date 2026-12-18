---
title: "T35. Float SIMD and integer reductions, compiled by zjit"
tags:
  - zrust
  - research
---

# T35. Float SIMD and integer reductions, compiled by zjit

Measured on this checkout before it was pushed, Apple M3 Max (`macOS-27.0.1-arm64`), pinned
`nightly-2026-11-24`, one codegen worker, `-C debuginfo=2`, no object cache. The numbers are the
provider audit, not a timing claim.

`tests/run-pass/simd_float.rs` (auto and `ZRUST_BACKEND=zjit`) and `tests/run-pass/simd_lanes.rs`
(stock rustc, zjit, the LLVM backend, and `-O`) printed their success line. The strict float
fixture is native on both units, including the allocator module:

| case | native | cache | llvm_compile | llvm_helpers |
| --- | ---: | ---: | ---: | ---: |
| simd-float-compare-mixed (auto, opt 0) | 2 | 0 | 0 | 0 |
| simd-float-compare-strict (zjit, opt 0) | 2 | 0 | 0 | 0 |

The other 16 fixtures in `scripts/bench_backend_audit.py` passed on the same run. Optimized units
and the wide-cast fixture still go to LLVM (`llvm_compile` 2 and 1). Atomics still count a helper
(`llvm_helpers` 1, `llvm_compile` 0). A funnel shift is still refused by zjit and compiled by the
LLVM backend; `tests/support/darwin-vector-ops.sh` checks that split.

This is one program of SIMD intrinsics, not a statement that every Rust vector program is native.
