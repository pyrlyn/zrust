---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T10. Phase A6: std hello world

Phase A6 of Track A (`docs/AGENT_PROMPT.md` §9). After phase A5 a `#![no_std]` program that defines the C `main` itself compiles and runs. A program with `std` needs three things nobody has written into it: the C `main` that starts the Rust runtime, the functions that route the allocator's calls to the allocator `std` brings, and the closure rustc passes to the runtime, with the `rust-call` ABI closures are called through.

Done means: `zrust-codegen` defines the C `main` of a program, which calls the `start` lang item with the Rust `main`, the arguments of the process and the `sigpipe` setting; compiles the allocator shim rustc asks a code generator for, as a module of its own; builds a closure value; passes and takes the arguments of a `rust-call` function; and lowers `black_box`. The ZRMIR carries what these need (version 4). `fn main() { println!("hello"); }` builds with `zrust` and `-C panic=abort`, links against the prebuilt `std`, and prints `hello`, with and without `-O`. What stays outside the phase is still refused, never compiled wrongly.

Check: `zig-out/bin/zrust build tests/run-pass/hello.rs -C panic=abort && ./hello` prints `hello`, and `zig build test` passes locally and in both CI jobs, with `tests/run-pass/hello.rs` no longer marked `unsupported`.

## Execution plan

1. ZRMIR version 4 (`src/zrmir/`, `shim/src/zrmir.rs`, `shim/src/encode.rs`, `docs/ZRMIR.md`): the `start` function and the name of the entry point, the width of the C `int` of the target, the visibility of the symbols a compiler defines on its own, and the table of allocator shim functions.
2. `shim/src/backend.rs`: when rustc wants an allocator shim, write it as one more ZRMIR module, compile it with `zrust-codegen` and hand the object to the linker as the allocator module.
3. `src/codegen/module.zig` and a new file for what has no MIR: the C `main`, and the allocator shim functions.
4. `src/codegen/function.zig`: a closure as an aggregate; a `rust-call` call, whose last argument is passed field by field; a body with `spread_arg`, which takes those fields into one tuple; the `black_box` intrinsic.
5. Tests: `tests/run-pass/hello.rs` loses `unsupported` and gets `-C panic=abort`. The other programs marked "needs phase A6" are tried: one that now runs is enabled, the rest say what they still wait for.
6. Docs: `docs/ZRMIR.md`, `README.md`, `plan/README.md`, `roadmap.md`.

Out of scope: unwinding (`-C panic=unwind`, cleanup blocks); a `#[global_allocator]` of the program's own is compiled only as far as the constructs above reach; intrinsics without a body in `core` other than `black_box`; closures that need more than the constructs above (coroutines, `dyn Fn` called by value); debug info; everything else phase A7 lists.
