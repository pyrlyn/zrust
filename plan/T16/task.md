---
status: in progress
priority: P1
complexity: 1
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T16. `zrust-codegen` crashes on a drop of an unsized value

A `drop` terminator whose place has no size of its own and whose glue is called by name (`DropGlue.direct`) kills
`zrust-codegen` with `panic: integer overflow` in `lowerDrop` (`src/codegen/function.zig`). The glue takes a wide
pointer, and the number of values passed was computed as `1 + @intFromBool(…)`: Zig gives the sum the type `u1`, so
it overflows exactly when the pointer carries a length. Dropping a `Box<[T]>` with a `T` that needs dropping, or a
struct that ends with such a slice, is enough.

Done means such a program compiles and drops its values as stock rustc's build does.

Out of scope, each already refused with "is not supported yet" rather than a crash: the size of a struct that ends
with an unsized field (freeing a `Box<Tail<[T]>>`), a `dyn Trait` field that other fields come before
(`Rc<dyn Trait>`), and unsized arguments (`Box<dyn FnOnce()>` calls).

Check: `zig build test --summary all` passes with the new `tests/run-pass/unsized_drops.rs`, built by stock rustc and by zrust (plain and `-O`) with the same output.

## Execution plan

1. Reproduce: build `Box<[Noisy]>` and `Box<Tail<[Noisy]>>` programs with `zig-out/bin/zrust rustc`.
2. `src/codegen/function.zig`, `lowerDrop`: pass the address alone or the address and what the pointer carries,
   without arithmetic on a `u1`.
3. `tests/run-pass/unsized_drops.rs`: a boxed slice, an empty one, a struct with a slice tail dropped in place.
4. Verify with `zig build test --summary all`.
