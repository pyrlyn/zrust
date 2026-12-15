# T43.7. Done

Merged as 66d6c59 (#85). zjit compiles an inline assembly block that only hides values from the optimizer (zmij's
`asm!("/*{0}*/", inout(reg) x)`) as a call of the single-thread fence helper between reading its inputs and writing
its outputs, the effect of LLVM's barrier. Without `--helpers` it stays refused. This removes the 9 "inline assembly
optimization barrier" refusals of zmij from rust-analyzer.

Tests: `tests/run-pass/asm_barrier.rs` (`zjit: strict`, compared with stock rustc) and
`tests/support/bare-asm-barrier.sh` (refused without helpers; with them the unit calls the fence helper and the helper
object defines it, weak on ELF).

Checks: local `mise run ci` on f10b3c8 exit 0, `zig build test` 958/958 steps succeeded; every GitHub check green on
4735624.
