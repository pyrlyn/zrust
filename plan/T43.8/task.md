---
status: in progress
priority: P0
complexity: 3
readiness: 70%
agent: Anthropic / claude-opus-5-5
---

# T43.8. 64-bit NEON vectors and `sqdmulh` in zjit

Part of T43. zmij, which rust-analyzer formats floats with, writes digits with 64-bit NEON vectors. It passes
`int32x2_t`, `uint32x2_t` and `uint16x4_t` directly to the Rust ABI functions of `core::arch`, which zjit refuses
("passing `_`, which is not a scalar, directly": 26 refusals). It also calls `llvm.aarch64.neon.sqdmulh`. Done means
zjit compiles both, with the same results as stock rustc, and zmij's unit no longer goes to LLVM (with T43.7).

Execution plan:

1. pyrlyn/zjit#123: the opaque vector shapes `i16x4` and `i32x2`. Then pin zjit in `build.zig.zon`.
2. `src/codegen/zjit/body.zig` `vectorShape`: 4×16 and 2×32 integer vectors of 8 bytes take those shapes.
3. `neonDoublingMulHigh`: `sqdmulh` of `v4i16`, `v8i16`, `v2i32` and `v4i32`, one lane at a time. It computes
   `(x * y) >> (bits - 1)` and saturates `MIN * MIN` to `MAX`.
4. `tests/run-pass/neon_d_vectors.rs` (`zjit: strict`): edge values of every shape, and zmij's split of eight digits,
   each checked against scalar arithmetic.
5. The controls that relied on `uint16x4_t` being refused: `tests/support/darwin-vector-abi.sh` checks `uint16x4_t`
   and `int32x2_t` from and to Clang, and refuses `float32x2_t` instead; `tests/zjit-refusals/simd_by_value.rs` names
   `Simd<f32, 2>`.

Check: `mise run ci`.
