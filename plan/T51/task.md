---
status: in progress
priority: P1
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T51. Run the right program when a test starts the package's binary

Found by ripgrep's integration tests. `zrust cargo test` on Apple Silicon fails for every package whose integration
tests start its binary (`CARGO_BIN_EXE_*`): what starts is the test again, which fails with
"error: Unrecognized option". `zrust-jit` names the program it runs in `ZRUST_JIT_MANIFEST`, so that a program can run
itself again through `current_exe`. A program started by another one inherits the name, and the runner takes that start
for such a rerun.

Done when a test can start the package's binary and itself, and ripgrep's integration tests no longer fail for this
reason.

## Plan

1. `src/jit_main.zig`: the launcher, which names its program, unsets the variable before it starts the runner.
2. `tests/support/cargo-jit.sh`: a test that starts the binary, and one that starts itself.
3. ripgrep's tests and `mise run ci`.
