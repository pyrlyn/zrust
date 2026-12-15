# T43.4. Done

Merged as 973d632 (#82). zjit passes 128-bit integers in Rust ABI pairs and computes `saturating_add`,
`saturating_sub`, `cttz`, `ctlz`, `ctlz_nonzero` and `float_to_int` of them. In the T43.1 report these were 132 + 18
+ 5 + 2 refusals in 23 rust-analyzer units; after T43.2 to T43.4 no 128-bit refusal was left
(`docs/perf/data/t43/rust-analyzer-auto-after-t43.4.txt`).

Checks on 56d6818 (the branch updated with main at 67d3eb1): local `mise run ci` exit 0, `zig build test` 958/958
steps succeeded, and every GitHub check green.
