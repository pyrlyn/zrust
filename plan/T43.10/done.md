# T43.10. Done

Merged as 16b7ac4 (#92), with pyrlyn/zjit#128. zjit takes calls and signatures of up to 64 arguments and refuses longer
ones by name.

Tests: `tests/run-pass/many_args.rs` (`zjit: strict`, compared with stock rustc),
`tests/zjit-refusals/seventy_args.rs` and `tests/support/darwin-fixed-variadic.sh`.

The tests are part of `mise run ci`, which passes on macOS arm64 on main at 5852f3a with the change of #185.
