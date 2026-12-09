---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T34. Compile SIMD intrinsics on vectors whose lane count is no power of two

A program that calls a SIMD intrinsic on `std::simd::Simd<u8, 3>` builds and runs under stock rustc and fails the whole
build under zrust: zjit refuses the unit ("the intrinsic `simd_eq` of a value that is not a vector") and the LLVM
lowering then stops with "the ZRMIR is inconsistent: a SIMD operation on a value that is not a vector". Found while
testing T33; approved by the owner by starting this work.

## What rustc does

Measured with `#[rustc_dump_layout(debug)]` under the pinned `nightly-2026-11-24` (rustc 1.102.0-nightly, commit
`20fe935d5`), the same for `aarch64-apple-darwin` and `x86_64-unknown-linux-gnu`:

| Type | Size | Alignment | Representation |
| --- | --- | --- | --- |
| `Simd<u8, 3>` | 3 | 1 | `Memory { sized: true }` |
| `Simd<u16, 5>` | 10 | 2 | `Memory { sized: true }` |
| `Simd<u8, 12>` | 12 | 4 | `Memory { sized: true }` |
| `Simd<u8, 4>` | 4 | 4 | `SimdVector { element: u8, count: 4 }` |

The cause is in rustc's layout code, `vector_type_layout` in
[`compiler/rustc_abi/src/layout.rs`](https://github.com/rust-lang/rust/blob/20fe935d50367c0ff8872c2ebfa050c5c99d9201/compiler/rustc_abi/src/layout.rs#L984-L1040)
(read at that commit): `std::simd::Simd` is `#[repr(simd, packed)]` (`library/portable-simd/crates/core_simd/src/vector.rs`
of the same toolchain), and a packed vector whose lane count is no power of two gets no padding, the largest alignment
that divides its size, and the representation `Memory`. A plain `#[repr(simd)]` type keeps the vector representation
and is padded to the next power of two.

rustc's LLVM backend then takes the lanes from the type, not from the layout: for every `simd_*` intrinsic it loads an
operand that is in memory as an LLVM vector of `simd_size_and_type` lanes and stores a result of such a type into its
place
([`compiler/rustc_codegen_llvm/src/intrinsic.rs`](https://github.com/rust-lang/rust/blob/20fe935d50367c0ff8872c2ebfa050c5c99d9201/compiler/rustc_codegen_llvm/src/intrinsic.rs#L772-L843),
read at that commit).

## Done means

- The lanes of such a vector are found by both code generators: the ZRMIR says what the lanes of a `repr(simd)` type
  are, since two types may share a layout and the layout of this one does not say.
- `tests/run-pass/simd_lanes.rs` has shapes of 3, 5, 6, 7, 12 and 63 lanes and passes under `// zjit: strict`, under
  `ZRUST_BACKEND=llvm`, with `-O` and under stock rustc.
- `tests/run-pass/simd_odd_lanes.rs` does the same through the API of `std::simd`, across calls and inside a struct,
  and on `#[repr(simd)]` types that are not packed.
- `zig build test` passes.
- `docs/ZJIT.md`, `docs/ZRMIR.md` and the entry in `ideas.md` are updated.

## Plan

1. `shim/src/zrmir.rs`, `shim/src/encode.rs`: an `adt` gets `simd`, the element type and the lane count rustc's own
   `simd_size_and_type` gives for a `repr(simd)` type; ZRMIR version 12.
2. `src/zrmir/schema.zig`, `src/zrmir/validate.zig`, `docs/ZRMIR.md`: the same field, checked (the element is a scalar,
   the lanes fit the size of the type, a layout that is a vector agrees with them).
3. `src/zrmir.zig`, `src/codegen/types.zig`, `src/codegen/simd.zig`: the LLVM lowering takes the lanes from
   the layout where it is a vector and from the type where it is not, and stores as many bytes as the lanes take.
4. `src/codegen/zjit/body.zig`: `lanesOf` does the same; the lane indices of a shuffle may be followed by padding.
5. `tests/run-pass/simd_lanes.rs`: the new shapes. `tests/run-pass/simd_odd_lanes.rs`: the API of `std::simd`.

Check: `zig build test`; `tests/run-pass/simd_lanes.rs` and `tests/run-pass/simd_odd_lanes.rs` under zjit (strict for the first), `ZRUST_BACKEND=llvm`, `-O` and stock rustc.

## Result

- The ZRMIR (version 12) says what the lanes of a `repr(simd)` type are (`simd` of an `adt`), from rustc's
  `simd_size_and_type`; `zrmir.simdLanes` gives both code generators the lanes of a place, from the layout where it is
  a vector and from the type where it is not.
- The LLVM lowering loads and stores such a vector as an LLVM vector of its lanes, as rustc does; a store writes the
  bytes of the lanes, which is the size of the type. zjit reads it lane after lane like any other vector in memory.
- The lane indices of a `simd_shuffle` may be followed by padding: a plain `#[repr(simd)]` vector of three `u32` is
  16 bytes. Both code generators asked for exactly as many bytes as the indices take, so a shuffle into three lanes
  failed for that reason too.
- `tests/run-pass/simd_lanes.rs` has twenty more shapes, of 3, 5, 6, 7, 12 and 63 lanes of every lane size, integers
  and floats. It keeps `transmute`: a packed vector is as large as the array of its lanes, so the sizes agree.
- `tests/run-pass/simd_odd_lanes.rs` uses such vectors through the API of `std::simd` (reductions, `to_bitmask`,
  `reverse`, float arithmetic, `select`, `saturating_add`, `cast`), passes them across calls, keeps one between two
  other fields of a struct, where a store of four bytes for three lanes would show, and does the same intrinsics on
  `#[repr(simd)]` types of three lanes that are not packed. zjit refuses part of it, so its unoptimized build is
  LLVM's.
- A load checks that the lanes fit the place, since nothing checks a layout that is a vector against its size.
- Cost: the kept ZRMIR of two test programs (`simd_lanes.rs` before this change, `enums.rs`) grows from 8 600 059 to
  8 604 144 bytes (+0.05%), a byte for every `adt`.

Two fixes were written for this task, one in each of two sessions. The other read the lanes from the shape of the
type (a struct whose one field is an array of scalars that fills the value) and left the format alone; the owner had
this one kept, with the tests of the other.

Not covered: float lanes under zjit beyond the operations that only move bits (refused as before, compiled by LLVM);
targets other than `aarch64-apple-darwin` are left to CI.
