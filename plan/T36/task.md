---
status: in progress
priority: P1
complexity: 3
readiness: 80%
agent: Cursor / grok-4.7
---

# T36. Cast SIMD lanes between floats and integers

T35 left `simd_cast` and `simd_as` between a float lane and an integer lane to LLVM. The scalar
conversions already exist. This uses them per lane. An out-of-range `simd_cast` saturates, which
is one result the intrinsic allows there; `simd_as` saturates because that is what Rust's `as` does.

Done means: `tests/run-pass/simd_cast.rs` passes under strict zjit, under LLVM, with `-O`, and
under the pinned stock rustc. Integer casts in `tests/run-pass/simd_lanes.rs` still pass.

Check: those two programs with `ZRUST_BACKEND=zjit` and with stock rustc.
