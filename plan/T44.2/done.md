# T44.2 done

In pyrlyn/zrust#80 (commit "T44.2: zrust-jit runs programs with its own linker, without LLVM"). `zrust-jit` links
only `libSystem`; `jit_mode.rs`, `jit_tls.rs` and `jit-debug-unwind.sh` pass in `zig build test`; tokio's 190 test
executables pass in JIT mode at `debuginfo=0` and `2` (see plan/T44/done.md); `mise run ci` passes.
