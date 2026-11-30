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

- Thread-local statics and `thread_local_ref` (zjit's objects have no TLS sections or TLS relocations), atomics and
  fences (zjit has no atomic instructions), SIMD vectors, `f16` and `f128` (no instructions and no ABI for them in zjit),
  inline assembly and LLVM intrinsics.
- Intrinsics without a body other than `abort`, `assert_inhabited`, `black_box`, `caller_location`, `catch_unwind`,
  `compare_bytes`, `copy`, `ctlz`, `ctpop`, `cttz` (and their `_nonzero` forms), `ptr_offset_from` (and `_unsigned`),
  `size_of_val`, `align_of_val` and `write_bytes`; one with a body in `core` is called.
- `cast` pass modes of mixed register kinds (an integer and a float in one value), C-variadic functions, calling
  conventions other than C and Rust (calling `cold` and `preserve_*` functions works).
- On Apple's AArch64, an integer narrower than 64 bits passed on the stack (Apple packs those; zjit gives every stack
  argument 8 bytes). A 128-bit integer that would go on the stack.
- Casts between floats and 128-bit integers; a `size_of_val` of a struct that ends with an `extern type`.
- A register live into a landing pad (zjit's `PadLiveIn`): zrust keeps every local in a slot, so this is rare.
- Link sections, `#[used(linker)]`, protected visibility, extern-weak linkage, `-C debuginfo` with line directives only
  and DWARF versions other than 4.

What zjit compiles since T20, with the features of pyrlyn/zjit#88 (indirect calls, pair and in-memory results,
stack arguments), #89 (unwind tables) and #94 (line tables):

- **Unwinding.** Every call that may unwind has a landing pad: `cleanup` blocks run and `resume` goes on with
  `_Unwind_Resume`, a `terminate` edge ends in the panic it names, and `catch_unwind` catches with
  `rust_eh_personality`. zjit writes `.eh_frame` with LSDAs on ELF and compact unwind on Mach-O.
- **Results in memory** (`sret`: `x8` on AArch64, the first argument on x86-64) and **pairs of scalars** in two
  registers, either way, also of mixed kinds (an integer and a float).
- **Calls through a function pointer or a vtable**, drops through a vtable, `Box<dyn FnOnce>` called by value.
- **Arguments on the stack** beyond the registers, both for calls and for the function's own parameters.
- **128-bit integers**: two halves in memory, add and subtract with the carry, compare, shift, multiply and divide
  through compiler-rt (`__multi3`, `__udivti3`, ...), checked operations, casts to and from 64-bit integers, `switch`
  on them, passed in two registers (an even pair on AArch64).
- Coroutine states (`async fn`), trait objects after other fields (aligned at run time from the vtable), equality of
  wide pointers.
- **Line tables.** Under `-g` every statement and call says its file, line and column (`loc`), and zjit writes DWARF 4
  `.debug_line` with a compile unit and a subprogram per function. A call is on the line of its callee (as in the LLVM
  lowering); code that MIR inlined has no frame of its own and is on the line of the call that brought it in. There are
  no variables and no types, as with LLVM. Backtraces and debuggers see the same file, line and column as with LLVM.

## Tests

- Run-pass programs with the header `// zjit: strict` (36 of the 44, every one zjit compiles alone) are built
  unoptimized with `ZRUST_BACKEND=zjit`, so zjit alone compiles them, then linked, run and compared with stock rustc.
  Among them: `panics`, `panic_in_cleanup`, `panic_in_c_abi`, `panic_abort` (unwinding), `ops` and `casts` (i128),
  `traits`, `closures` and `unsized_drops` (vtables), `line_tables` (DWARF, compared line and column). Every other
  run-pass program is built unoptimized in `auto` mode, its units split between zjit and LLVM.
- The object of each strict program is read in full by LLVM 22's `llvm-readobj` (headers, sections, symbols,
  relocations) and `llvm-objdump` (disassembly with relocations): Mach-O arm64 on macOS, ELF x86-64 on Linux.
- Refusals: `ZRUST_BACKEND=zjit` on a program with a thread-local static names the reason, `auto` falls back on the
  same program, `ZRUST_BACKEND=zjit` with `-O` and an unknown `ZRUST_BACKEND` are errors.

## tokio

See [`BENCH_TOKIO.md`](BENCH_TOKIO.md#zjit-t20). In short: zjit compiles 90.4% of the units of tokio's test build
(14.8% after T18), all 1,607 tests pass, and the build takes 14.2% less CPU time and 12.5% less wall time than with
LLVM alone, below stock rustc in wall time. Most of the rest is refused for atomics, mixed-register `cast` pass
modes and thread-locals.
