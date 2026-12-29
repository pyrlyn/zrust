# T43.8. Done

Merged as 191f92f (#90), with pyrlyn/zjit#123. zjit passes integer vectors of 4×16 and 2×32 bits directly and computes
`llvm.aarch64.neon.sqdmulh` lane by lane, so zmij's unit no longer goes to LLVM.

Tests: `tests/run-pass/neon_d_vectors.rs` (`zjit: strict`, compared with stock rustc),
`tests/support/darwin-vector-abi.sh` (from and to Clang, with `float32x2_t` still refused) and
`tests/zjit-refusals/simd_by_value.rs`.

The tests are part of `mise run ci`, which passes on macOS arm64 on main at 5852f3a with the change of #185.
