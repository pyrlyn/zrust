# T40.3. Compile rust-analyzer: done

Merged as PR #77 (`672da25`).

- Jobserver: tokens of a pipe jobserver are requested through the helper thread and waited for at most 2 ms; the
  rust-analyzer build no longer stops for good with every rustc blocked in `read()`.
- `exact_div` in both code generators; volatile loads and stores (and their unaligned forms) in the LLVM half, zjit
  still refusing them; the shim interns the result type of every fixed-array subslice.
- ZRMIR 13: `inline_asm.instruction_free`. zjit copies inputs to outputs; the LLVM half keeps an optimisation
  barrier for comment-only blocks (the owner's commit `5195eb6` in the PR, with `tests/support/bare-asm-barrier.sh`).

Checked with `tests/run-pass/bare_asm.rs`, `volatile.rs`, the subslice case in `array_subslice.rs` and `exact_div`
in `intrinsics.rs`; `mise run ci` on macOS arm64 (one flaky `tests/multi-crate` link failure on the first run, then
clean) and GitHub CI on ubuntu, macOS and Windows. With ZRust, `cargo build -p rust-analyzer --bin rust-analyzer`
finishes, the binary prints its version, and lldb resolves a breakpoint in `VersionInfo::fmt`; the five-round
benchmark of `docs/perf/t40/rust-analyzer.md` (PR #75) ran on this build.
