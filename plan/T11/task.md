---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T11. Phase A7, part 1: the std test programs

The first part of phase A7 of Track A (`docs/AGENT_PROMPT.md` §9). After A6 a hello world runs, and five of the seven programs in `tests/run-pass/` that use `std` are still refused: each stops at a construct that code from `alloc` and `std` is full of. This part gives the code generator those constructs, so that programs with `Box`, `Vec`, `String`, maps, iterators, trait objects and thread-locals build and run while panics still abort.

Done means: `zrust-codegen` implements the intrinsics without a body in `core` that these programs reach (`cttz`, `ctpop`, `compare_bytes`, `copy`, `write_bytes`, `ptr_offset_from_unsigned`, `size_of_val`, `align_of_val`, `assert_inhabited`, `abort_immediate`, `atomic_load`, `atomic_xadd`, and the ones that come up behind them), the cast `box_deref_transmute`, thread-local statics with the `thread_local_ref` rvalue, and a field of a variant rustc gives no layout of its own because it cannot exist. `arith.rs`, `closures.rs`, `collections.rs`, `statics.rs` and `traits.rs` build with `zrust -C panic=abort`, run, and print what stock rustc's builds print, with and without `-O`. What stays outside the part is still refused, never compiled wrongly.

Check: `zig build test` passes locally and in both CI jobs, with no program in `tests/run-pass/` marked `unsupported`.

## Execution plan

1. Probe: build each of the five programs, fix the first refusal, repeat. The census of their ZRMIR, which gave the list above, says where to start; what hides behind the first refusals is found on the way and added here.
2. `src/codegen/intrinsics.zig` (new): the intrinsics without a body, one function per family: bit counting through `llvm.cttz` / `llvm.ctpop`; memory through `memmove`, `memset` and `memcmp`; pointer distance; sizes and alignments of values, also unsized ones; atomics; the ones that only assert or abort. `function.zig` keeps the call terminator and hands such a callee over.
3. `src/codegen/function.zig`: `box_deref_transmute`; `thread_local_ref`; fields of a variant that cannot exist.
4. `src/codegen/module.zig`, `globals.zig`: thread-local globals, declared and defined.
5. `docs/ZRMIR.md` and both declarations of the format if a construct needs more than the format says (a new version then); the shim only if the format changes.
6. Tests: the five programs lose `unsupported`; `intrinsics.rs` for the intrinsics, each family whole, and `never.rs` for a variant that cannot exist, both checked against stock rustc.
7. Docs: `README.md`, `plan/README.md`, `roadmap.md`.

What the probe found behind the first refusals:

- The format had to grow, to version 5. An intrinsic's generic arguments (`generic_args`): the operands do not say what `size_of_val::<T>` measures or which ordering an atomic access asks for. Whether a type has values (`uninhabited` of a layout), for `assert_inhabited`. How a thread-local static is addressed (`tls_model` of the target).
- A call of drop glue that does nothing (`drop_in_place::<u8>`), which rustc neither makes nor calls: the shim writes it as a `goto`. Without that `collections.rs` and `traits.rs` did not link.
- Making an enum a variant that cannot exist is a trap, as in rustc's LLVM backend.
- The families are done whole, since the standard library reaches their other members from the same code: all the atomics, `ctlz` with the `nonzero` variants, `bswap`, `bitreverse`, `ptr_offset_from`, and `raw_eq`, which array `==` uses.
- `panics.rs` builds with debug assertions again: `core::fmt` checks its preconditions through `ctpop`, which is there now.

Out of scope, the later parts of A7: unwinding (`invoke`, `landingpad`, `resume`, programs built without `-C panic=abort`); function and argument attributes and what the `-O` pipelines need from them; debug info; the rustc UI subset with its runner and the 90% pass rate. Also out: intrinsics no committed program reaches (SIMD, floating-point math beyond what comes up, `va_arg`, volatile accesses).
