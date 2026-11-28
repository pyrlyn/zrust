---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T12. Phase A7, part 2: unwinding

The second part of phase A7 of Track A (`docs/AGENT_PROMPT.md` §9). After the first part every test program builds and runs, and every one that uses `std` needs `-C panic=abort`: a call that may unwind into a cleanup block is refused, because there are no landing pads. This part builds them, so that a panic runs the destructors on its way, can be caught, and a program is built the way rustc builds one by default.

Done means: `zrust-codegen` lowers a call, a drop and an assertion whose callee may unwind as an `invoke`, with a landing pad in front of the cleanup block the MIR names; `resume`; the unwind action `terminate` and the terminator `abort`, which call the panic function rustc has for them; and the intrinsic `catch_unwind`. The function gets the personality function of the program. The programs in `tests/run-pass/` that use `std` build without `-C panic=abort`, and new ones panic, run destructors while unwinding, catch the panic and die where rustc's builds die, plainly and with `-O`. What stays outside the part is still refused, never compiled wrongly.

Check: `zig build test` passes locally and in both CI jobs, with the programs that use `std` built without `-C panic=abort`.

## Execution plan

1. The format, version 6 (`docs/ZRMIR.md`, `src/zrmir/schema.zig`, `shim/src/zrmir.rs`, `shim/src/encode.rs`): what `rustc_public` drops on the way. The module names the personality function (`eh_personality`); the unwind action `terminate` and the terminator `abort` name the panic function they call, which rustc picks by a reason `rustc_public` does not carry.
2. `src/codegen/function.zig`: the blocks a run can get to now include the cleanup block of a call that may unwind. One helper makes the call or the `invoke` for calls, drops and assertions alike; a landing pad per cleanup block keeps what was caught in a slot of the function, and `resume` takes it from there. A call that must not unwind gets a landing pad that calls the panic function and never returns. The terminator `abort`.
3. `src/codegen/intrinsics.zig`: `catch_unwind`, as the function `__rust_try` rustc's LLVM backend makes for it, and as a plain call when panics abort.
4. Tests: the programs that use `std` lose `-C panic=abort`. New programs: destructors run in order while a panic unwinds and the program exits with 101; `catch_unwind` and `resume_unwind`, also across a thread; a panic inside a destructor that runs because of a panic, and a panic that reaches an `extern "C"` function, abort. Each is checked against stock rustc by the runner.
5. Docs: `README.md`, `plan/README.md`, `roadmap.md`.

What the test programs needed on top of the plan: a constant that holds a piece of a `TypeId` (looking at what a panic carries), and the intrinsics `caller_location` (`panic_any`) and `arith_offset` (the error of `thread::spawn`). The runner keeps the standard error of a program that is expected to abort out of the test output.

Out of scope: unwinding on targets that use funclets instead of landing pads (MSVC, wasm), which stay refused; function and argument attributes (`nounwind`, `uwtable`, `cold` on calls in cleanup blocks) and what the `-O` pipelines need from them; debug info; the rustc UI subset.
