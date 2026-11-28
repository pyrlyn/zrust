# T10. Done

ZRust compiles a hello world that uses `std`: it links against the prebuilt `std` and prints `hello`, built plainly and with `-O`. Two things such a program needs have no MIR, and `zrust-codegen` builds both from what the ZRMIR names (`src/codegen/shims.zig`): the C `main(argc, argv)`, which hands the Rust `main` to the `start` lang item and returns its exit code, and the functions the allocator is called through, which pass their calls on to the allocator that is linked in. The shim writes the allocator functions as a module of its own and hands its object to rustc as the allocator module, the way rustc's own backends do. The function lowering gained what `std`'s runtime start uses: a closure is built as the struct of what it captures, a `rust-call` call passes the fields of its last operand as arguments of their own and a body with a `spread_arg` takes them back, a closure that captures nothing becomes a function pointer, and `black_box` gives back its argument. This closes phase A6.

The format is ZRMIR version 4: `name` and `start` of the entry, `c_int_width` of the target, and `allocator_shim` and `default_visibility` of a module.

Three things differ from the plan. A switch on a constant is now decided where rustc decides it (`try_const_mono_switchint`), which the plan did not foresee: rustc does not hand over functions that are called only from the side such a switch rules out, and `tests/run-pass/enums.rs` did not link without `-O` until the code generator left those sides out too (`4230ea8`). The cast of a closure to a function pointer, which the hello world does not contain, was added for the new test. And of the six other programs that use `std`, one runs (`enums.rs`); the headers of the other five name the construct of phase A7 each waits for.

Pull request: https://github.com/pyrlyn/zrust/pull/11 (commits `fa2c727`, `4d68668`, `4230ea8`, `e827aea`, `c85eae1`, `70b4be2`, `e8e5990`).

## How it was checked

- The exit criterion, on macOS arm64: `zig-out/bin/zrust build tests/run-pass/hello.rs -C panic=abort -o hello && ./hello` prints `hello` and exits with 0, and so does the build with `-O`.
- `zig build test --summary all` on macOS arm64: 259 of 259 steps. It includes `test-run-pass`, which builds `hello.rs`, `enums.rs` and the new `closure_calls.rs` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares them with their headers. `closure_calls.rs` is `no_std` and calls closures through `Fn`, `FnMut`, `FnOnce`, `dyn Fn` and `dyn FnMut`, with captures and arguments in registers and in memory, and a function and a function pointer as closures; every failed check returns its own code. Its ZRMIR has 15 `rust-call` calls, three of them through a vtable, 10 bodies with a `spread_arg` and 5 closure aggregates.
- The five programs still marked `unsupported` are checked by the same run to be refused with the "is not supported yet" error.
- `nm` on the hello world shows the allocator functions (`__rust_alloc`, `__rust_dealloc`, `__rust_realloc`, `__rust_alloc_zeroed`, `__rust_no_alloc_shim_is_unstable_v2`) defined in the binary.
- CI on `e8e5990`, run https://github.com/pyrlyn/zrust/actions/runs/46163674849: `build (macos-latest)` and `build (ubuntu-latest)` pass, and so does the SonarCloud quality gate. The Linux job is the only run of this part on x86_64.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after A6"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- Every test program is built with `-C panic=abort`; without it the hello world is refused at its first call with a cleanup block.
- The refusals of this part have no test of their own: a program that defines the entry point's symbol itself, a target whose programs do not start in a C `main(argc, argv)`, an allocator function the code generator cannot make sense of. None of them was provoked.
- A program with its own `#[global_allocator]` was not built: the allocator module follows rustc's list of methods for whichever allocator the program has, and only the default one was run.
- The output was compared with stock rustc by what the programs do, not instruction by instruction: stock rustc's IR for the C `main` and for the allocator functions was read in its source, not in its output.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
