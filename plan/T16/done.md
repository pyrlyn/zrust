# T16. `zrust-codegen` crashes on a drop of an unsized value — done

A `drop` of a value without a size of its own no longer kills `zrust-codegen`. `lowerDrop` in
`src/codegen/function.zig` counted the values a directly called drop glue takes as `1 + @intFromBool(…)`, a sum Zig
gives the type `u1`: it overflowed exactly when the place was reached through a wide pointer. The slice of arguments
is now the address alone, or the address and what the pointer carries, built without arithmetic. The other
`@intFromBool` sums in `src/` have a `usize` operand and were left alone.

Pull request: https://github.com/pyrlyn/zrust/pull/18 (commit `98e03a0`).

## How it was checked

- `tests/run-pass/unsized_drops.rs` (new): a boxed slice, an empty boxed slice, and a struct with a slice tail
  dropped in place. Without the fix it aborts the code generator with `panic: integer overflow` at
  `function.zig:942`; with it stock rustc and zrust (plain and `-O`) print the same lines.
- `zig build test --summary all` on top of `main` with T14: 354/354 steps succeeded.
- `zig fmt --check src build.zig` is clean.

## Left as it was

Each is refused with "is not supported yet", not a crash:

- freeing a `Box<Tail<[T]>>`: the size of a struct that ends with an unsized field (`sizeAndAlign` in
  `src/codegen/intrinsics.zig`) needs facts the ZRMIR does not carry;
- a `dyn Trait` field that other fields come before (`Rc<dyn Trait>`);
- unsized arguments (a call of a `Box<dyn FnOnce()>`).
