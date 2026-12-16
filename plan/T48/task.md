---
status: in progress
priority: P1
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T48. Compile 128-bit discriminants in zjit

The reviewed rustc UI suite ([`docs/UPSTREAM_TESTS.md`](../../docs/UPSTREAM_TESTS.md)) had three strict refusals on
Apple Silicon, all for one reason: reading the discriminant of a `repr(i128)` or `repr(u128)` enum, "an integer of 128
bits is not supported by zjit". The tag of such an enum was already written, matched on and read as a narrower integer.

Done when the 46 reviewed cases pass in strict mode with no LLVM service, and a run-pass program covers discriminants
that differ only above 64 bits, negative ones, the ends of both types, enums with fields and an enum of one variant.

## Plan

1. `src/codegen/zjit/body.zig`: both halves of the tag for a 128-bit discriminant. A layout no `repr` gives stays a
   refusal.
2. `tests/run-pass/wide_discriminant.rs`, strict.
3. The suite again, `mise run ci`.
