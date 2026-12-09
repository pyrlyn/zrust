---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T33. Compile the SIMD intrinsics a tokio build still sends to LLVM

On top of T25's branch a clean build of tokio's tests (`cargo test -p tokio --features full --lib --tests --no-run`,
tokio `0dfdc6ac`, Apple AArch64) compiles 1009 of its 1031 codegen units with zjit. The other 22 go to LLVM, and a
unit LLVM compiles costs several times what zjit takes for it. Every refusal left in those units but one is a SIMD
intrinsic on a vector shape that zjit has no register form for:

| Refusal | Units | Sites |
| --- | ---: | ---: |
| `simd_eq` | 15 | 47 |
| `simd_shuffle` | 10 | 44 |
| `simd_splat` | 9 | 40 |
| `simd_bitmask` | 9 | 40 |
| `simd_or` | 9 | 20 |
| `simd_reduce_all` | 9 | 20 |
| `simd_extract` | 6 | 7 |
| `simd_ge`, `simd_lt` | 6 | 12 |
| `simd_shr`, `simd_shl`, `simd_add` | 2 | 9 |
| `simd_cast` | 1 | 1 |
| `llvm.aarch64.neon.umaxp.v16i8`, `llvm.aarch64.neon.tbl1.v16i8` | 1 | 2 |
| an integer of 128 bits | 1 | 4 |

A vector lives in memory in this code generator and reaches a register only where a call passes it. So an intrinsic
that zjit has no vector form for can be built lane by lane from scalar loads, scalar operations and scalar stores, on
every target and for every lane type and count, without a new zjit feature.

Done means: those intrinsics compile under zjit for integer and pointer lanes of 8 to 64 bits (and float lanes
where the operation only moves bits), the register forms T25 has stay in use where they apply, each intrinsic has a
`zjit: strict` test that compares its lanes with values computed without SIMD, and the count of LLVM units of the
tokio test build is measured again with the build time and the target size.

Check: `zig build test` passes, tokio's own tests pass when built this way, and `ZRUST_ZJIT_VERBOSE=1` on the tokio test
build reports fewer than 22 LLVM units.

## Plan

1. `src/codegen/zjit/body.zig`: a `Lanes` view of a vector place (element, count, stride) and helpers that load and
   store every lane, or a register of lanes at a time (`Pieces`); a lowering from scalar operations of `simd_eq/ne/lt/le/gt/ge`, `simd_and/or/xor`, `simd_add/sub/mul`,
   `simd_shl/shr`, `simd_cast`, `simd_splat`, `simd_extract`, `simd_insert`, `simd_shuffle`, `simd_bitmask`,
   `simd_reduce_all/any`, `simd_select`; the existing register forms fall back to it instead of refusing.
2. The same for `llvm.aarch64.neon.umaxp.v16i8` and `llvm.aarch64.neon.tbl1.v16i8`.
3. The 128-bit refusal is an enum whose tag is a niche of a 128-bit integer (`Option<NonZero<u128>>`): read and write
   the tag in both halves in `discriminantOf` and `setDiscriminant`; `tests/run-pass/wide_niche.rs`.
4. `tests/run-pass/simd_lanes.rs` (`zjit: strict`), calling the intrinsics on local vectors so that no vector crosses
   a call, and a NEON test for the two LLVM intrinsics.
5. `docs/ZJIT.md`: what is built lane by lane and what is still refused.
6. Measure: LLVM units, clean build time and target size of the tokio test build, against T25's branch
   (`docs/perf/2026-12-t33-simd-lanes.md`).
7. The controls of T25 that expected a refusal of these intrinsics (`tests/support/darwin-vector-ops.sh`,
   `scripts/bench_backend_audit.py`) check the native build instead, and a comparison of float lanes
   (`tests/zjit-refusals/simd_float_compare.rs`) is the refusal they keep.
