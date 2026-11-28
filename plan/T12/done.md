# T12. Done

ZRust builds a program the way rustc builds one by default, with panics that unwind. A call, a drop and an assertion whose callee can unwind are an `invoke`, made by one helper (`callOrInvoke` in `src/codegen/function.zig`). A cleanup block has one landing pad in front of it, which stores what it caught in a slot of the function, and `resume` loads the slot. A callee that must not unwind gets a landing pad with a filter that lets nothing through and a call of the panic function rustc has for it (`panic_cannot_unwind`, `panic_in_cleanup`); the terminator `abort` calls the same function. The blocks a body can get to now include the cleanup block of a callee that can unwind. The intrinsic `catch_unwind` goes through `__rust_try`, one internal function per module with the only landing pad that catches, and is a plain call where panics abort. All of it is the IR rustc's LLVM backend emits. This is the second part of phase A7; the parts after it are in `roadmap.md`.

The format is ZRMIR version 6: the module names the personality function (`eh_personality`), and the terminator `abort` and the unwind action `terminate` name the panic function they call. rustc picks that function by a reason `rustc_public` drops, so the shim reads the reason from rustc's own MIR of the block. The validator checks the new symbols.

Three things the test programs needed were not in the plan. A constant that holds a piece of a `TypeId` is lowered (the number itself, as a pointer): `downcast_ref` on what a panic carries reads one. The intrinsics `caller_location` (`panic_any`) and `arith_offset` (the error of `thread::spawn`) are lowered; for the first the shim writes the location into the call. And the runner keeps the standard error of a program that is expected to abort out of the test output, where the runtime of `std` says why it aborts.

Pull request: https://github.com/pyrlyn/zrust/pull/15 (commits `7cf5863`, `745985f`, `af5eda0`, `c13fdce`, `3bbcde1`, `9d95c9b`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 330 of 330 steps. It includes `test-run-pass`, which builds each of the 39 programs in `tests/run-pass/` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares what they print and how they end with their headers.
- Both CI jobs of the pull request passed on its last commit: `build (macos-latest)` and `build (ubuntu-latest)`. SonarCloud's quality gate passed after one finding was fixed (`mem::forget` of a value with a destructor in a test, commit `9d95c9b`).
- The nine programs that use `std` (`arith.rs`, `closures.rs`, `collections.rs`, `enums.rs`, `hello.rs`, `intrinsics.rs`, `never.rs`, `statics.rs`, `traits.rs`) lost `-C panic=abort` and pass as before.
- `tests/run-pass/unwinding.rs` (new): destructors run in order while a panic unwinds, through a vector and through a trait object; `catch_unwind` hands over a `&str`, a `String` and a `u32`; a failed bounds check unwinds; a destructor that panics outside of a panic unwinds; `resume_unwind`; a panic in another thread reaches `join`. Its expected lines are what stock rustc's build prints.
- `tests/run-pass/panic_exit.rs` (new): a panic leaves `main`, the values on the way are dropped, the exit code is 101.
- `tests/run-pass/panic_in_cleanup.rs` (new): a destructor panics while a panic unwinds; the program prints rustc's message for that and dies of `SIGABRT`. This runs the landing pad that calls `panic_in_cleanup`.
- `tests/run-pass/panic_in_c_abi.rs` (new): a panic reaches the edge of a function with the C ABI; its value is dropped, the program prints rustc's message and dies of `SIGABRT`. This runs the terminator `abort`.
- `tests/run-pass/panic_abort.rs` (new): a `std` program built with `-C panic=abort`; `catch_unwind` runs what it is given, and a panic aborts before anything is dropped.
- The LLVM IR of `panic_in_c_abi.rs` was read against what stock rustc emits for the same constructs (`invoke`, `landingpad … cleanup`, `landingpad … filter`, `resume`, `__rust_try`).
- A header that expects the wrong output still fails a program whose standard error is not shown: checked once by changing a header, which failed all three runs of that program.
- `zig fmt --check build.zig src`.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after the second part of A7"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- The landing pad that calls `panic_cannot_unwind` is built (`panic_in_c_abi.rs` has one) and no test runs it: the test reaches that function through the terminator `abort`.
- The refusal of this part has no test: a target without landing pads (MSVC, wasm) was not built for.
- A foreign function that unwinds into Rust (`extern "C-unwind"`) and a foreign exception were not tried, and neither was a program that panics under `-C panic=abort` through such a function.
- The output was compared with stock rustc by what the programs print and how they end, not instruction by instruction.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
