# T9. Done

ZRust compiles programs that drop values, use trait objects and panic. `zrust-codegen` lowers the `drop` terminator as a call of the drop glue rustc names, or of the first entry of a vtable where the value is a trait object, which may be null. An unsizing cast adds to its pointer what the ZRMIR says: a length, the address of a vtable, or the slot of a supertrait's vtable. A call through a vtable loads its entry and passes the data pointer alone. A failed `assert` calls the panic function rustc has for its message, with the operands the message needs and the caller's location, which a `#[track_caller]` function takes as its last argument and passes on. Overflow checks are left out where the compilation does not ask for them. A block no jump leads to is a bare `unreachable`, and a switch on a runtime check goes only where rustc already decided. An intrinsic with a body in `core` is called as the function it is. This closes phase A5.

The format is ZRMIR version 3: `overflow_checks` of a module, `can_unwind` of an ABI, the metadata of an `unsize` cast, the panic function of an `assert`, and the ABI of virtual drop glue.

Three things differ from the plan. `tests/run-pass/panics.rs` is built with `-C debug-assertions=off`: with them on `core::fmt` checks its preconditions through the `ctpop` intrinsic, which has no body in `core` and stays for a later phase. The test runner read the header of a program without telling the build system, so Zig 0.17, which caches the configuration, kept running a program with the flags it had before an edit; the files are declared now (`87ce799`). And the shim, which now looks at the types of every unsizing cast, follows a pointer through a pattern type (`NonNull`'s field): two programs that are refused for another reason contain such a cast.

Pull request: https://github.com/pyrlyn/zrust/pull/10 (commits `c9e406f`, `4240b61`, `1cb5d13`, `87ce799`, `ba0431d`, `5dbaeec`, `a1a7764`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 245 of 245 steps. It includes `test-run-pass`, which builds the new programs `drops.rs`, `objects.rs` and `panics.rs` with stock rustc once and with zrust twice (plain and `-O`), runs all three and compares them with the header: exit code 0, where every failed check of a program returns its own code. `panics.rs` panics in child processes, and its panic handler compares the message and the location with what the code expected.
- `bounds.rs` and `overflow.rs`, which existed before, now end as stock rustc's builds do: the panic reaches the program's handler, which aborts (`SIGABRT`). Before this part a ZRust build trapped, and the runner expected a different signal from each compiler.
- CI on `a1a7764`, run https://github.com/pyrlyn/zrust/actions/runs/46160159072: `build (macos-latest)` and `build (ubuntu-latest)` pass, and so does the SonarCloud quality gate. The Linux job is the only run of this part on x86_64.
- Scratch programs, not committed: indexing by a range, `ptr.add` in a debug build and the integer `max` and `min` compile and run; the intrinsics `raw_eq`, `compare_bytes`, `black_box` and `ctpop`, closures, and `==` on wide pointers are refused.

SonarCloud failed the first head (`5dbaeec`) on one line of `drops.rs`: `mem::forget` of a value with a destructor. The value is held in `ManuallyDrop` now (`a1a7764`); the code generator did not change.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after A5"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 was run only in CI; on a developer machine only aarch64 was.
- Every test program is built with `-C panic=abort`. A call with a cleanup block, and a call that must not unwind of a function that can, are refused; no committed test has a program that is refused for exactly that.
- The other refusals of this part (a field of a `dyn` type that other fields come before, a trait object passed by value, an intrinsic without a body) have no test of their own either: they were seen with scratch programs or not reached at all.
- The output was compared with stock rustc by what the programs do, not instruction by instruction: stock rustc's IR for these programs was not read.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
