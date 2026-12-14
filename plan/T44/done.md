# T44 done

PRs: pyrlyn/zjit#120 (`JitImage`), pyrlyn/zrust#80 (T44.1 and T44.2).

`zrust-jit` links and runs a program's objects with its own Mach-O arm64 linker (`src/jit/`) on zjit's executable
memory instead of LLVM ORC. The runner links only `libSystem`. Release builds are untouched. docs/ZJIT.md "JIT mode"
describes how it works now and what is still limited.

How it was checked (macOS arm64, Apple Silicon):

- `otool -L zig-out/bin/zrust-jit`: only `/usr/lib/libSystem.B.dylib`.
- `zig build test-jit-link`: 12 tests, one of which links and runs two objects written by zjit's `object.Module`.
- `tests/jit/jit_mode.rs` (emulated TLS), `tests/jit/jit_tls.rs` (native TLS, destructors at thread exit) and
  `tests/support/jit-debug-unwind.sh` (a panic across 16 zjit codegen units with `Drop`, an LLDB breakpoint at a
  source line and a backtrace with files and lines) pass in `zig build test` through the native runner.
- tokio in JIT mode, 190 test executables: `debuginfo=0` 1,591 passed, 0 failed, `net_unix_pipe` timed out (the
  known `fifo_multiple_writes` hang, also seen with a normally linked nightly build; it passes when rerun);
  `debuginfo=2` 1,607 passed, 0 failed, none timed out.
- Time per tokio test executable to its first result (`--list`, median of 3 rounds of all 190): 15 ms at
  `debuginfo=0` and 16 ms at `debuginfo=2` (18 ms registered with debuggers), against 189 ms and 205 ms for main's
  ORC runner on the same objects.
- `mise run ci` passes on the PR's commit; GitHub CI on the PR.

Not provided, named as limits in docs/ZJIT.md: hosts other than macOS arm64; code larger than a branch's 128 MiB
reach (a debug rust-analyzer has 74 MB of `__text`); `RUST_BACKTRACE` symbol names for JIT-ed frames (debuggers
have them). No zjit blocker remains for the runner: it takes zjit's objects, native thread-locals included, as they
are.
