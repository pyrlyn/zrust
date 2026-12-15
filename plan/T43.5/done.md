# T43.5. Done

Merged as cadeecf (#83). On Apple's AArch64, zjit passes each half of a Rust ABI scalar pair that lands past x7 at its
own scalar's size and alignment, as stock rustc does, including a pair split between x7 and the stack.
`tests/support/wide-pair-abi.sh` checks `&str`, `Option<u32>`, `(bool, u16)`, `Option<i8>`, `(f64, u32)` and a split
`(u16, i16)` against objects of the pinned stock rustc in both directions.

With T43.2 to T43.8 combined, rust-analyzer (`auto`, opt-level units excluded) went from 838 to 868 of 872 units on
zjit. The narrow-stack refusals left after it are casts, not pairs (T43.9).

Checks on a2b0fff (the branch with main at 973d632): local `mise run ci` exit 0, `zig build test` 958/958 steps
succeeded, and every GitHub check green.
