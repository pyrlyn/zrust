# T43.6. Done

Merged as 816d914 (#89), with pyrlyn/zjit#122. An array of function pointers in `__DATA,__mod_init_func` or
`.init_array` goes to the initializer section of the object, and the loader runs it before `main`. Anything else in
such a section is refused by name.

Tests: `tests/run-pass/initializers.rs` (`zjit: strict`, compared with stock rustc) and
`tests/zjit-refusals/initializer_data.rs`. rust-analyzer has no refusal for a section left ([T43](../T43/done.md)).

The tests are part of `mise run ci`, which passes on macOS arm64 on main at 5852f3a with the change of #185.
