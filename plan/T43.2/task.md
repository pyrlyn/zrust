---
status: in progress
priority: P0
complexity: 3
readiness: 60%
agent: Anthropic / claude-opus-5-5
---

# T43.2. Volatile reads and writes in zjit

Part of T43. zjit refused `volatile_load`, `volatile_store` and their `unaligned_` forms, because nothing kept its
optimizer from merging or dropping the accesses; T40.3 (#77) gave them to the LLVM half only, so a strict zjit build of
rust-analyzer stops at them. Done means zjit compiles them with real volatile accesses, a strict run-pass test agrees
with stock rustc, and the runtime-length volatile intrinsics are still refused, with a test.

Execution plan:

1. pyrlyn/zjit: a `volatile` flag on `load` and `store` (text: a trailing `volatile`). A function with one is object
   code, which the optimizer leaves as written; both compilers already emit each access as one instruction, in order.
   Tests: text round trip, `opt.optimize` keeps the accesses, the compiled code has one memory instruction per access.
2. `build.zig.zon`: zjit pinned to the merge of that PR.
3. `src/codegen/zjit/body.zig`: a scalar is one volatile access of its width, a pair one per half (as rustc), any other
   value pieces of 8, 4, 2 and 1 bytes with the volatile side volatile, inline at any size.
4. Tests: `tests/run-pass/volatile.rs` becomes `zjit: strict` and covers bool, f64, a pair, a 200-byte array and a
   128-bit integer; `tests/zjit-refusals/volatile_set_memory.rs` checks that a runtime-length volatile fill is refused.

Depends on #77 (T40.3), which adds the intrinsics to the LLVM half and the first version of `volatile.rs`.

Check: zjit `zig build test`; here `zig build test-run-pass`, `zig build test`, `mise run ci`.
