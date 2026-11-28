# T14. Done

A program built by ZRust under `-g` or `-C debuginfo` now carries DWARF line tables: a debugger and a backtrace find the file, the line and the column of the code they stop in, also of code that was inlined. The module has a compile unit, a subprogram for every function with rustc's names and flags, and a location on every instruction rustc gives one, with the chain of call sites for inlined code. This is the fourth part of phase A7; the part after it is in `roadmap.md`.

The debug info is built in Zig, in `src/codegen/debuginfo.zig` (new), through LLVM's `DIBuilder`, by the rules of `rustc_codegen_llvm` and `rustc_codegen_ssa`: a location before each statement and terminator, the call instruction where the call itself is written, the pad that ends the program at the span of the body, none for the prologue, an `alloca`, a cleanup landing pad, an unreachable block and `__rust_try`. The shim maps nothing to LLVM. The format is ZRMIR version 8, which carries what only rustc knows: what the session asked for (`debug`), files with a directory and a checksum, the namespaces and the subprograms, the source scopes of a body with what MIR inlining put where, the scope of every statement and terminator, and `fn_span` of a call. Spans are the ones debug info uses: a column counts bytes, a span out of a macro is the macro call. The validator checks the new tables.

Three things are done in a way the plan did not name. One subprogram describes a function and every inlined copy of it in the module, where rustc makes one per function a copy is in: less metadata, the same line table. `fn_span` was added to the format after the first comparison with rustc's table showed the call instruction one column off. And `-C debuginfo=line-directives-only` is refused by the code generator, because LLVM's C API has no such emission kind and emitting line tables for it would be an approximation.

Pull request: https://github.com/pyrlyn/zrust/pull/17 (commits `fc57cec`, `dd3e43b`, `aa5a99e`, `3084a31`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 346 of 346 steps, 10 of 10 unit tests. It includes `test-run-pass`, which builds each of the 41 programs in `tests/run-pass/` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares what they print and how they end.
- `tests/run-pass/line_tables.rs` (new), built with `-g`: prints the frames of its own backtrace (the function, the line and the column) through a function that stays out of line, a generic one that is inlined, a method in a module and a closure. Its expected lines are what stock rustc's build prints, and both zrust builds print the same. By hand it also matched rustc with `-C debuginfo=line-tables-only`, `-C debuginfo=1`, `-g -Z dwarf-version=5` and `-g -C panic=abort`.
- The line table of a probe program was compared with stock rustc's (`llvm-dwarfdump --debug-line` of the `.dSYM`, rows per function, aarch64-apple-darwin, without optimization): every row of rustc's table is in ZRust's for all 7 functions. The 8 rows only ZRust has come from statements rustc builds no instruction for.
- `llvm-dwarfdump --verify` of the plain and the `-O` build: no errors.
- The metadata was compared with rustc's in the IR (`--emit=llvm-ir`): the compile unit, the two module flags and the subprograms agree in everything listed above; what rustc has more is under the known gaps.
- Both CI jobs of the pull request passed on commit `3084a31`, the last one before this report: `build (macos-latest)` and `build (ubuntu-latest)`. SonarCloud's quality gate passed with no new issues.
- `zig fmt --check build.zig src`.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after the fourth part of A7"), those of the format in `docs/ZRMIR.md` §10. Beyond them:

- The line tables were compared with rustc's on aarch64 macOS alone. On Linux x86_64 (ELF, no `.dSYM`) they are covered by the backtrace of `line_tables.rs` in CI, not by a comparison.
- The comparison was made without optimization. With `-O` only the backtrace of the test and `llvm-dwarfdump --verify` were checked: the two compilers inline differently there, so the tables are not expected to match row by row.
- No test reads the DWARF or the IR: the one test checks what a backtrace resolves, six frames of one program. A wrong location elsewhere would not fail it.
- The levels and flags compared by hand (`line-tables-only`, `-C debuginfo=1`, DWARF 5, `-C panic=abort`) have no test program; what the shim and the code generator refuse has no test either.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
