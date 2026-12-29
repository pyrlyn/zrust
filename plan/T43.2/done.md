# T43.2. Done

Merged as 1b304bf (#86), with pyrlyn/zjit#121. zjit compiles `volatile_load`, `volatile_store` and their `unaligned_`
forms as real volatile accesses that its optimizer leaves alone, and still refuses the ones of a runtime length.

Tests: `tests/run-pass/volatile.rs` (`zjit: strict`, compared with stock rustc) and
`tests/zjit-refusals/volatile_set_memory.rs`.

The tests are part of `mise run ci`, which passes on macOS arm64 on main at 5852f3a with the change of #185.
