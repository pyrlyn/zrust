# T41 done

PR: https://github.com/pyrlyn/zrust/pull/76

All three gaps are closed. docs/ZJIT.md "JIT mode (opt-in)" describes the result, the cost and what stays limited.

1. Debug info: `zrust-jit-ld` keeps the program's objects one by one (hard links) instead of `ld -r`, whose debug
   map pointed at objects rustc deletes. JIT mode works with `debuginfo=2`.
2. LLDB: the runner registers JIT-ed code through the GDB JIT interface (`LLVMOrcLLJITEnableDebugSupport`).
   `zrust-jit <launcher>` runs the launcher's manifest.
3. Error 5: an LLVM 22 JITLink bug ends `__unwind_info` at the last merged record, not the last function. Upstream
   fixed it in llvm-project 3700e7cebb, which is in no release yet. `src/jit_unwind.zig` works around it by keeping
   the last function's record unmerged and its symbol live.

How it was checked:

- `tests/support/jit-debug-unwind.sh` runs in `zig build test` and passes. It fails on main's runner and on a runner
  without registration.
- The unit tests of `src/jit_unwind.zig` pass.
- `mise run ci` passes on macOS arm64.
- tokio in JIT mode: 190 of 190 test executables pass with `debuginfo=0` and with `debuginfo=2`.
- Cost of a run: registration adds about 2 ms per executable at `debuginfo=0` and about 7 ms at `debuginfo=2`.
  Separate objects cost about 20–25 ms per run, against the 22 ms per build that `ld -r` cost.
