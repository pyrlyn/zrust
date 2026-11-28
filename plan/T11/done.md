# T11. Done

ZRust builds and runs the five programs in `tests/run-pass/` that use `std` and were still refused after A6: `arith.rs`, `closures.rs`, `collections.rs`, `statics.rs` and `traits.rs`, plainly and with `-O`, with panics that abort. What they needed is what code from `alloc` and `std` is full of. The intrinsics rustc has no body for are lowered in a module of their own (`src/codegen/intrinsics.zig`), each family whole: bit counting and byte order (`ctlz`, `cttz` and their `nonzero` forms, `ctpop`, `bswap`, `bitreverse`), memory (`copy`, `write_bytes`, `compare_bytes`, `raw_eq`), pointer distance (`ptr_offset_from`, `ptr_offset_from_unsigned`), the size and alignment of a value, also of a slice, a `str` and a trait object (`size_of_val`, `align_of_val`), every atomic access, and the ones that only assert or abort (`assert_inhabited`, `abort_immediate`). A thread-local static is a thread-local global, addressed through `llvm.threadlocal.address` in the TLS model rustc picked. A field of a variant the enum's layout leaves out is at offset 0, and making an enum such a variant is a trap, as in rustc's LLVM backend. The dereference of a `Box` (`box_deref_transmute`) is lowered as the transmute it is. This is the first part of phase A7; the parts after it are in `roadmap.md`.

The format is ZRMIR version 5: `generic_args` of an intrinsic callee, `uninhabited` of a layout and `tls_model` of the target. The shim also writes a direct call of drop glue that does nothing as a `goto`, and refuses a thread-local static of another crate that has to be reached through a function.

What the probe found behind the first refusals is listed in `plan/T11/task.md`. Three things beyond it differ from the plan. `traits.rs` now prints the name of each animal next to what it says: the method `name` was never called, rustc warned about it, and the runner fails a build that writes to stderr. `panics.rs` is built with debug assertions again, which A5 had switched off because `core::fmt` checks its preconditions through `ctpop`. And the branch was rebased once before it was pushed: its base, the branch of T10, reached `main` as a restack with the same tree, so the pull request is against `main`.

Pull request: https://github.com/pyrlyn/zrust/pull/14 (commits `5d0de26`, `1bfb06d`, `e343056`, `1d0757e`, `6fc8fc9`, `ac00651`, `7f10b8f`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 290 of 290 steps. It includes `test-run-pass`, which builds each of the 34 programs in `tests/run-pass/` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares them with their headers. No program is marked `unsupported` any more.
- The five programs and the two new ones, built by zrust and by stock rustc, plain and with `-O`: 14 pairs, the same output and the same exit code in each.
- `tests/run-pass/intrinsics.rs` (new) calls every family through the standard library and prints the results: bit counts and byte order of several widths, `copy` over overlapping ranges, `write_bytes`, comparisons of slices and of arrays, pointer distances in both directions, sizes and alignments of sized and unsized values, the atomic operations in all five orderings, with signed and unsigned `max` and `min` told apart, `compare_exchange` that succeeds and that fails, the weak one, both fences and arithmetic on an atomic pointer. Its expected lines are what stock rustc's build prints.
- `tests/run-pass/never.rs` (new) builds and takes apart a `Result<u32, Never>`, whose `Err` variant has no bytes in the layout.
- `statics.rs` reads a `thread_local!` value; `collections.rs` and `traits.rs` link, which they did not before the drop glue that does nothing became a `goto`.
- `zig fmt --check build.zig src` reports nothing.
- CI on `7f10b8f`, run https://github.com/pyrlyn/zrust/actions/runs/46168264383: `build (macos-latest)` and `build (ubuntu-latest)` pass, and so does the SonarCloud quality gate, with no new issues. The Linux job is the only run of this part on x86_64.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after the first part of A7"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- Every test program is still built with `-C panic=abort`; unwinding is the next part of A7.
- The refusals of this part have no test of their own: an intrinsic no test program reaches, `assert_inhabited` of a type without values, `size_of_val` and `align_of_val` of a struct that ends with an unsized field or of an extern type, emulated TLS, a thread-local static of another crate that needs its access function. None of them was provoked.
- The trap for a variant that cannot exist is built and never run: nothing can call the function of `never.rs` that holds it.
- The tests run on one thread, so nothing observes that an atomic access has the ordering it was asked for, that a fence is there, or that a thread-local static is one per thread.
- The output was compared with stock rustc by what the programs print, not instruction by instruction.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
