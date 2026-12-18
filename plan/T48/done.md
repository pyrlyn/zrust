# T48. Compile 128-bit discriminants in zjit

The discriminant of a `repr(i128)` or `repr(u128)` enum is read as both halves of its tag. A 128-bit discriminant whose
tag is of another size or in a niche, which no `repr` gives, is refused with that reason.

All 46 reviewed rustc UI cases now pass in strict mode on Apple Silicon (43 before), 41 through zjit alone and 5 in the
frontend only. `tests/run-pass/wide_discriminant.rs` runs in strict mode and prints what stock rustc's and ZRust's LLVM
builds print. `mise run ci` passed on Apple Silicon.
