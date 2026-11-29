# T17. Build tokio with ZRust and benchmark it against stock rustc — done

ZRust builds tokio's whole test build (every dependency, build script and proc macro) and all 1,607 tests of its
190 test binaries pass. Medians of three clean builds: 34.2 s and a 2,016.5 MB target directory, against 25.2 s and
2,385.4 MB with stock rustc 1.100.0 (+35.7% time, −15.5% size). The size is smaller only because ZRust emits line
tables and no incremental work products; against stock rustc with line tables only it is 15% larger and 50% slower.
The full numbers and the method are in [`docs/BENCH_TOKIO.md`](../../docs/BENCH_TOKIO.md).

## What was fixed

- SIMD: a vector is passed as an LLVM vector (`abi.zig`, `types.zig`), vector registers of a `cast` pass mode are
  LLVM vectors; the `simd_*` intrinsics tokio's dependencies reach are in the new `src/codegen/simd.zig`.
- Calls of a C-variadic function (the type of the callee has its fixed parameters only and is variadic); defining one
  stays refused. Calls of `llvm.*` intrinsics.
- `saturating_add`, `saturating_sub`, `ptr_mask`.
- A constructor without a body in `rustc_public` (another crate's `Result::Err` used as a function): the shim asks
  rustc for its MIR.
- The fallback body of an intrinsic is named by its `Item` instance, so the symbol matches the one the defining
  crate exports.
- `assert_zero_valid` and `assert_mem_uninitialized_valid` that hold become a `goto`, as in rustc's backends.
- Comparing wide pointers, address first and then metadata. The discriminant of a type without values is poison.
- `size_of_val`/`align_of_val` of a struct or tuple that ends with an unsized field; ZRMIR version 9 adds the
  `#[repr(packed)]` alignment of an ADT (`pack`) for it.
- Coroutines: an aggregate builds one unresumed with its upvars, its states are its layout's variants, prefix fields
  are reached outside any variant.
- A trait object passed by value as the receiver of a method called through its vtable.

## How it was checked

- `tests/run-pass/tokio_needs.rs` (new): each construct above, built by stock rustc and by zrust with the same output.
- `zig build test --summary all`: 364/364 steps succeeded. `zig fmt --check src build.zig` is clean.
- `scripts/bench_tokio.py --runs 3 --test`: every build succeeded, test results in `docs/BENCH_TOKIO.md`.

## Left as it was

- ZRust returns no work products to rustc, so incremental rebuilds recompile every unit of a changed crate.
- Defining a C-variadic function, the rest of the SIMD intrinsics, and a `dyn` field after other fields of a value
  passed by value are still refused by name.
