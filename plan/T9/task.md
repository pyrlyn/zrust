---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T9. Phase A5, part 4: drops, trait objects and panic functions

The last part of phase A5 of Track A (`docs/AGENT_PROMPT.md` §9). After the third part a program can hold any value that needs no destructor and no vtable, and a failed assertion ends it with a trap. This part gives the code generator the three things left: values that are dropped, trait objects, and the panic a failed assertion really is.

Done means: `zrust-codegen` lowers the `drop` terminator through the drop glue rustc names, also the glue in a vtable; the unsizing casts to a trait object and from one to a supertrait; calls through a vtable; and `assert` as a call of the panic function rustc has for the message, with the caller's location, which `#[track_caller]` functions take and pass on. The ZRMIR carries what these need (version 3). `#![no_std]` programs that use them build with `zrust`, run, and behave as with stock rustc, with and without `-O`: the same values dropped in the same order, and the same panic message and location in the program's own panic handler. What stays outside the part is still refused, never compiled wrongly.

Check: `zig build test` passes locally and in both CI jobs, including `zig build test-run-pass` with the new programs `drops.rs`, `objects.rs` and `panics.rs` in `tests/run-pass/`.

## Execution plan

1. Test programs first: write the `no_std` programs above, check them with stock rustc, and dump their ZRMIR, with and without `-O`, to see which constructs they really contain.
2. ZRMIR version 3 (`src/zrmir/`, `shim/src/zrmir.rs`, `shim/src/encode.rs`, `docs/ZRMIR.md`): what an `unsize` cast adds to its pointer, the panic function of an `assert`, the ABI of virtual drop glue, whether a call with an ABI may unwind, whether the compilation checks arithmetic.
3. `src/codegen/function.zig`: the caller's location as an argument taken and passed; assertions as calls of their panic functions; drops; blocks no jump leads to; a callee that cannot unwind; intrinsics with a body in `core`.
4. `src/codegen/function.zig`, `src/codegen/globals.zig`: places of a `dyn` type, calls through a vtable, the unsizing casts, pointers to vtables in constants.
5. `build.zig`: a panic of a ZRust build ends as one of stock rustc's does.
6. Docs: `docs/ZRMIR.md`, `README.md`, `plan/README.md`, `roadmap.md`.

Out of scope: unwinding (cleanup blocks and landing pads, `-C panic=unwind`); intrinsics without a body in `core`; closures and the `rust-call` ABI; a trait object passed by value; a field of a `dyn` type that other fields come before; comparing wide pointers; `std` (A6).
