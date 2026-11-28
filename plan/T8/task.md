---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T8. Phase A5, part 3: enums and the `cmp` operator

The third part of phase A5 of Track A (`docs/AGENT_PROMPT.md` §9). After the second part a value may be a struct, a tuple, an array or a slice, but not one of several variants: no `Option`, no `Result`, no `match` on anything but integers. This part gives the code generator enums.

Done means: `zrust-codegen` lowers values of enum types in both encodings rustc uses, a tag that holds the discriminant and a niche: the `discriminant` rvalue, the `set_discriminant` statement, the `downcast` projection and the fields behind it, and the `adt` aggregate of a variant. It lowers the `cmp` operator, whose result is a `core::cmp::Ordering`. `#![no_std]` programs that use these build with `zrust`, run, and give the same result as with stock rustc, with and without `-O`. What stays outside the part is still refused, never compiled wrongly.

Check: `zig build test` passes locally and in both CI jobs, including `zig build test-run-pass` with the new programs `variants.rs`, `options.rs` and `ordering.rs` in `tests/run-pass/`.

## Execution plan

1. Test programs first: write the `no_std` programs above, check them with stock rustc, and dump their ZRMIR, with and without `-O`, to see which constructs they really contain.
2. `src/codegen/function.zig`: a place remembers the variant it is seen as; a field of a variant takes its offset from the layout of that variant; reading the discriminant from a tag or a niche, writing it, building a variant. How a tag stands for a discriminant goes into its own file, `src/codegen/enums.zig`.
3. `src/codegen/rvalue.zig`: the `cmp` operator.
4. Docs: `docs/ZRMIR.md` if the format has to change, `README.md`, `plan/README.md`.

Out of scope, the last part of A5: drops, vtables, `dyn Trait` and the `unsize` cast to one; calling the panic functions on a failed assertion. Also out: coroutines and closures, whose layouts have variants too; what the earlier parts left out and this one does not name.
