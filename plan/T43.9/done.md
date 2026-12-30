# T43.9. Done

Merged as 62ec3cb (#87). On Apple's AArch64, an aggregate of at most 8 bytes that the Rust ABI casts to one integer
gets the stack slot LLVM gives it. A cast of several registers beside a packed argument is still refused.

Tests, all against stock rustc or Clang in both directions: `cast_stack` in `tests/support/wide_pair_abi_*.rs` and
`tests/support/darwin_packed_named.{rs,c}`.

The tests are part of `mise run ci`, which passes on macOS arm64 on main at 5852f3a with the change of #185.
