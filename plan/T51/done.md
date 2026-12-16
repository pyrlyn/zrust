# T51. Run the right program when a test starts the package's binary

A launcher names the program it runs, so it now unsets `ZRUST_JIT_MANIFEST` before it starts `zrust-jit`. A program that
runs itself again through `current_exe` starts the runner without a launcher and works as before.

`tests/support/cargo-jit.sh` has a test that starts the package's binary and one that starts itself. With the launcher
of before the first one runs the test again and fails. ripgrep 16.0.0, built by a local experiment with zjit
([T49](../T49/task.md)), failed 318 of its 1,377 tests before this change and none after it. `mise run ci` passed on
Apple Silicon.
