---
status: in progress
priority: P2
complexity: 3
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T34. SIMD intrinsics on vectors whose lane count is no power of two

A program that uses a SIMD intrinsic on `Simd<u8, 3>` does not build with zrust, whatever the code generator: zjit
refuses the unit ("the intrinsic `simd_eq` of a value that is not a vector"), and the LLVM lowering that takes it over
fails the build ("a SIMD operation on a value that is not a vector"). Stock rustc compiles and runs the program. Found
while testing T33, and present before it.

The cause is the layout. `core::simd::Simd<T, N>` is `#[repr(simd, packed)]`, and for a lane count that is no power
of two rustc gives such a type the layout of memory: an aggregate of `N` lanes and no padding (`Simd<u8, 3>` is 3
bytes aligned to 1, `Simd<u32, 3>` 12 bytes aligned to 4), where a vector register would be padded. Both code
generators take the lanes of a SIMD operand from a layout that is a vector and from nothing else.

Done means both code generators find the lanes of such a value from its type, a struct whose one field is the array
of its lanes, as rustc does (`Ty::simd_size_and_type`), and the SIMD intrinsics on it give what stock rustc gives:
with zjit, with LLVM at `-O0` and with `-O`.

Check: `zig build test` passes with `tests/run-pass/simd_lanes.rs` (vectors of 3, 5, 6, 7, 12 and 63 lanes under zjit strict, and LLVM at `-O`) and `tests/run-pass/simd_odd_lanes.rs` (the API of `std::simd` on such vectors, LLVM at `-O0` and `-O`), each printing what stock rustc prints.

## Plan

1. One helper for both code generators (`src/codegen/simd_lanes.zig`): the lane scalar and the lane count of a SIMD
   value, from a vector layout, or else from the type (a struct with one field that is an array of scalars) checked
   against the layout's size.
2. zjit (`src/codegen/zjit/body.zig`, `lanesOf`): take the lanes from the helper. The operations already work on
   vectors in memory, piece by piece, so nothing else changes.
3. LLVM (`src/codegen/simd.zig`, `src/codegen/types.zig`): build `<N x T>` from the helper's lanes; load and store
   it at the place's alignment, and store a value whose LLVM type is padded past the layout (`<3 x i8>` takes four
   bytes) without writing beyond the place.
4. Tests: lane counts 3, 5, 6, 7, 12 and 63 in `tests/run-pass/simd_lanes.rs`, compared with the operation done on
   arrays; `tests/run-pass/simd_odd_lanes.rs` for the API of `std::simd`, vectors across calls and inside a struct,
   and `#[repr(simd)]` types that are not packed; a unit test of the helper.
5. The indices of a `simd_shuffle` are a vector of `u32` that is not packed, so with such a count they are padded:
   both code generators read the indices and accept the bytes after them.
6. `docs/ZJIT.md`, and the entry of `ideas.md` this task came from goes away.
