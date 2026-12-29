# T33. Compile the SIMD intrinsics a tokio build still sends to LLVM

Merged in [#65](https://github.com/pyrlyn/zrust/pull/65) (`e4165e6`). zjit builds these intrinsics lane by lane. Tests, all `zjit: strict`:
`simd_lanes.rs`, `neon_bytes.rs` and `wide_niche.rs` in `tests/run-pass/`.

Units of the tokio test build that go to LLVM: 22 to 0 of 1031, measured with build time and target size
([report](../../docs/perf/2026-12-t33-simd-lanes.md)) and again after T35
([recheck](../../docs/perf/2026-12-t35-tokio-recheck.md)). 1,606 tokio tests passed; `fifo_multiple_writes` was left
out because it hangs on that machine under stock rustc too.

The refusal this task kept as a control, a comparison of float lanes, compiles since T35. The control is now
`tests/zjit-refusals/simd_funnel.rs`.
