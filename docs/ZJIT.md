# zjit: the code generator of unoptimized builds

At opt-level 0 ZRust compiles a codegen unit without LLVM: `src/codegen/zjit.zig` and `src/codegen/zjit/body.zig`
lower its ZRMIR to the IR of [pyrlyn/zjit](https://github.com/pyrlyn/zjit), and zjit writes the relocatable object
(Mach-O on macOS, ELF on Linux, AArch64 or x86-64). zjit is a Zig package (`build.zig.zon`), pinned to the merge of
pyrlyn/zjit#86, which added object files and the IR beyond integers; no zjit code lives in this repository.

## Which code generator runs

`ZRUST_BACKEND` chooses, for every unit of a `zrust-codegen` run:

| value | what happens |
| --- | --- |
| `auto` (default) | zjit for an unoptimized object (`-C opt-level=0`, `--emit=obj`); LLVM for anything optimized, for `--emit=llvm-ir`, and for a unit zjit refuses |
| `llvm` | LLVM for every unit, as before T18 |
| `zjit` | zjit for every unit; a unit zjit refuses, or an optimized one, is an error naming the reason |

Any other value is an error. `-O` and release builds therefore stay on LLVM unless `ZRUST_BACKEND=zjit` asks for
the impossible, which is refused.

**The fallback is per codegen unit.** zjit compiles a whole unit or nothing: the first construct it cannot compile
refuses the unit with a reason that names the function, the block and the statement (`refuse, never approximate`),
and LLVM compiles that unit from scratch. The units of one crate may thus come from both code generators; they
follow the same ABI and link together. `ZRUST_ZJIT_VERBOSE=1` prints, for each unit, `zjit` or
`LLVM, zjit refused it: <reason>` on the standard error.

## How a body is lowered

As in `function.zig`, but on zjit's IR: every local lives in a frame slot, every use loads it into a virtual register
(an integer extended as its type is signed or not, or an `f32`/`f64`), and every store writes it back with the width of
its type. Larger values are bytes, copied by loads and stores up to 64 bytes and by `memcpy` beyond. What zjit has
no instruction for is built from the ones it has: unsigned 64-bit division and remainder, overflow checks, float
negation (the sign bit), float remainder (`fmod`/`fmodf`), saturating float-to-integer casts, `u64` to float, and
`switch` (a chain of comparisons). Statics, constants and anonymous allocations are data symbols with relocations;
a symbol that may be defined elsewhere is reached through the GOT, an internal one directly. Linkage and visibility
map onto global, local, weak and hidden symbols.

## What zjit refuses

A unit with any of these goes to LLVM (or fails under `ZRUST_BACKEND=zjit`):

- **Unwinding.** zjit writes no unwind tables, so a call, a drop or an assertion whose callee may unwind is refused
  unless unwinding cannot reach this function. With `-C panic=abort` panics abort and this goes away; with the default
  `panic=unwind` (Cargo's tests always) every unit that calls code which may panic is refused.
- Calls through a function pointer or a vtable (zjit has no indirect call), drops through a vtable.
- Returning a pair of scalars (two registers), returning a value in memory on AArch64 (the pointer goes in `x8`,
  outside zjit's argument registers), and `cast` pass modes of mixed register kinds.
- More arguments than there are registers (zjit passes nothing on the stack), C-variadic functions, calling
  conventions other than C and Rust (calling `cold` and `preserve_*` functions works).
- 128-bit integers, `f16` and `f128`, thread-local statics, link sections, `#[used(linker)]`, protected visibility,
  extern-weak linkage, inline assembly, LLVM intrinsics, and intrinsics without a body other than `abort`,
  `black_box`, `caller_location`, `copy` and `write_bytes` (one with a body in `core` is called).
- **Debug info.** zjit writes no DWARF. A unit is compiled without line tables even under `-g`; backtraces and
  debuggers see symbols only.

## Tests

- Run-pass programs with the header `// zjit: strict` (`exit42`, `fib`, `bounds`, `locals`, `loops`, `overflow`,
  `puts`, `references` and `floats`, the float one) are built unoptimized with `ZRUST_BACKEND=zjit`, so zjit alone
  compiles them, then linked, run and compared with stock rustc. Every other run-pass program is built unoptimized in
  `auto` mode, its units split between zjit and LLVM.
- The object of each strict program is read in full by LLVM 22's `llvm-readobj` (headers, sections, symbols,
  relocations) and `llvm-objdump` (disassembly with relocations): Mach-O arm64 on macOS, ELF x86-64 on Linux.
- Refusals: `ZRUST_BACKEND=zjit` on a program with `i128` names the reason, `auto` falls back on the same program,
  `ZRUST_BACKEND=zjit` with `-O` and an unknown `ZRUST_BACKEND` are errors.
- By hand: the strict programs also build for `x86_64-apple-darwin` and run under Rosetta, and their ELF x86-64 objects
  (`--target x86_64-unknown-linux-gnu`) read cleanly.

## tokio

See [`BENCH_TOKIO.md`](BENCH_TOKIO.md#zjit-t18). In short: the test build succeeds and all its tests pass with zjit
on by default, but zjit takes only about one unit in seven, almost all others refused for unwinding, pair returns and
AArch64 in-memory returns, and the build is no faster than with LLVM alone (within 1% of CPU time).
