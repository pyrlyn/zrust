# T34. Compile SIMD intrinsics on vectors whose lane count is no power of two

Merged in [#67](https://github.com/pyrlyn/zrust/pull/67) (`be67b0b`); the task's own "Result" section says what changed. `tests/run-pass/simd_lanes.rs` and
`tests/run-pass/simd_odd_lanes.rs` run in `zig build test` at `-O` and without optimization, against stock rustc.

The run with `ZRUST_BACKEND=llvm` was done by hand then and is not part of the suite.
