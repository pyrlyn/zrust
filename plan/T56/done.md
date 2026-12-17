# T56. Five hundred of rustc's own run-pass tests, at 90%

[#115](https://github.com/pyrlyn/zrust/pull/115). 497 of 500 tests pass with the default code generator (99.4%) and 484
with strict zjit (96.8%), compared with stock rustc at the same commit. Hosted CI on Linux now fails on a failure that
is not listed, on a listed one that passes, below 90%, and on a wrong result in strict mode.

1. **The list.** `tests/ui-subset.txt` has 500 tests by path and SHA-256, at even distances among the 2,605 the rule
   allows. `scripts/rust_ui_subset.py select` writes it without looking at a result.
2. **The run.** `mise run ui-subset` reuses the comparison and the accounting of `scripts/rust_upstream_suite.py`.
   Output that stock rustc does not repeat, or that comes from threads, is not compared; exit status still is.
3. **Three errors of ZRust it found, fixed here.** The caller location of a method call was the start of the expression.
   The rvalue `reborrow` was lowered nowhere. Volatile fills and copies of any length were lowered nowhere, and now go
   through LLVM. Each has a test in `tests/run-pass/`.

Three tests are listed as failing, with the reason beside each: two make the pinned `rustc_public` panic on the type of
an async or `iter!` closure, one needs the unstable `unsized_fn_params`.

Checked: the hosted run at `4c70860` passed on Linux, macOS and Windows, with the two rates above from its Linux job,
where the 500 tests take 47 s in both modes. `mise run ci` and `mise run smoke` passed on Apple Silicon.

Not covered: the 500 tests have not run on macOS or Windows. Strict zjit refuses 14 of them by name, among them the
volatile intrinsics (on purpose, T43.2) and, on x86-64, `llvm.x86.sse2.pause` from the standard library's channels.
