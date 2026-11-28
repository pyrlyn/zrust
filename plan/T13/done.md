# T13. Done

ZRust's LLVM IR now says what rustc's says beyond how values are passed. A function and a declaration carry `nounwind`, `noreturn`, `uwtable`, `"frame-pointer"`, `"probe-stack"`, `"target-cpu"`, `"target-features"`, the inlining attributes, `cold`, `optnone`, `optsize`, `minsize`, `memory(...)`, the allocator attributes, `unnamed_addr`, `dso_local`, the link section and the alignment. An argument and a result carry, at a function and at a call, `align`, the extension of a small integer, `sret`, `byval` and `inreg` always, and when optimizing `noundef`, `nonnull`, `noalias`, `readonly`, `writable`, `nofree`, `captures`, `dereferenceable`, `range`, `dead_on_unwind` and `dead_on_return`; a `cast` pass mode carries its own. A call in a cleanup block is `cold`. A static has its link section and is in `llvm.used` or `llvm.compiler.used` when it is `#[used]`. The module has the "PIC Level", "PIE Level", "RtLibUseGOT", "uwtable" and "frame-pointer" flags. The C `main`, the allocator's functions and `__rust_try` get what rustc gives them. This is the third part of phase A7; the parts after it are in `roadmap.md`.

Every one of these is decided in Zig, where `rustc_codegen_llvm` decides it and from the same facts: `src/codegen/attributes.zig` (new) for functions, statics and the module, `passing` in `src/codegen/abi.zig` for arguments and results. The shim maps nothing to LLVM. The format is ZRMIR version 7, which carries what only rustc knows: a table `fn_attrs` named by every function symbol (what `codegen_instance_attrs` says of the instance), the session's unwind tables, frame pointers, stack probes and red zone, the link section and `used` of a static, the special role of an allocator method, the attributes of a `cast` pass mode, and which blocks are cleanup. The validator checks the new table and the alignment of a function.

Two things are done in a way the plan did not name. `dso_local` is set by making a symbol `hidden` and putting its visibility back, because LLVM's C API has no setter for it. And the module flags are written as metadata by hand (`llvm.module.flags`), with the merge behaviours rustc uses.

Pull request: https://github.com/pyrlyn/zrust/pull/16 (commits `eb45bc4`, `2d0483f`, `57cfdeb`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 338 of 338 steps. It includes `test-run-pass`, which builds each of the 40 programs in `tests/run-pass/` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares what they print and how they end.
- `tests/run-pass/attributes.rs` (new): `ffi_const` and `ffi_pure` imports, `#[inline]`, `#[inline(always)]`, `#[cold]`, `#[optimize(size)]`, `#[optimize(none)]`, a diverging function, `&mut`, `&`, slices, `&str`, `Option<&u8>`, `NonZeroU32` and `Box<u32>` across calls that stay out of line, a struct passed by value twice to a callee that writes to it, an `sret` result with a panic while it is built, small integers and a large struct through the C ABI, `#[target_feature]`, `#[link_section]` on a function and on a static, `#[used]`, a static aligned to 64 bytes. Its expected lines are what stock rustc's build prints.
- The IR of a probe program was compared with stock rustc's (`rustc --emit=llvm-ir` against `zrust-codegen --emit=llvm-ir`, aarch64-apple-darwin): every `define`, `declare`, global, call-site attribute set and module flag, normalized. Without optimization 72 lines are identical; with `-O`, before the passes run, 50 are. What differs is listed under the known gaps. The attribute lines of `attributes.rs` were compared the same way and are identical.
- Both CI jobs of the pull request passed on commit `57cfdeb`, the last one before this report: `build (macos-latest)` and `build (ubuntu-latest)`. SonarCloud's quality gate passed with no new issues.
- `zig fmt --check build.zig src`.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after the third part of A7"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- x86_64 and ELF were run only in CI; the IR was compared with rustc's on aarch64 macOS alone. What differs there ("PIE Level", which symbols are `dso_local`, the names of target features) is covered by the programs running, not by a comparison.
- `zrust-codegen --emit=llvm-ir` prints the IR after the passes, so the `-O` comparison was made with the pipeline switched off in a local build; there is no flag for it and no test repeats the comparison.
- The comparison shows three differences that stay: helper functions only one side instantiates; `rust_eh_personality`, declared as `i32 (...)` without attributes; a `Box`, `nonnull` here and `dereferenceable` in rustc's IR, because rustc's LLVM is newer than the 22 that is linked.
- No test reads the IR: the programs check behaviour, and an attribute that is missing changes speed, not output. A wrong one (`noalias`, `readonly`, `dead_on_return`) would change output under `-O`, which is what `attributes.rs` is built to show.
- The stack probe modes other than the inline one, a function alignment, `no_builtins`, `-C force-frame-pointers`, `-C no-redzone` and `-Z use-sync-unwind` are implemented and no test program asks for them.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
