---
title: "zjit: the code generator of unoptimized builds"
tags:
  - zrust
  - reference
---

# zjit: the code generator of unoptimized builds

At opt-level 0 ZRust compiles a codegen unit without LLVM: `src/codegen/zjit.zig` and `src/codegen/zjit/body.zig`
lower its ZRMIR to the IR of [pyrlyn/zjit](https://github.com/pyrlyn/zjit), and zjit writes the relocatable object
(Mach-O on macOS, ELF on Linux, AArch64 or x86-64). zjit is a Zig package (`build.zig.zon`), pinned to
[pyrlyn/zjit merge bb4c7bb](https://github.com/pyrlyn/zjit/commit/bb4c7bb90755d8167e7281e4f34a9f789683aaf2)
(the merge of pyrlyn/zjit#130, pair results with a float beside opaque vectors; it includes #129's vector arguments
beside indirect and pair results, #128's calls and
signatures of up to 64 arguments, #123's opaque vector shapes
i16x4 and i32x2, #122's `.init_array` and `__mod_init_func` sections, #121's volatile loads and stores, #107–#112 for the opaque vector shapes and the packed narrow argument ABI, and #120's `JitImage`);
no zjit code lives in this repository.

## Which code generator runs

`ZRUST_BACKEND` chooses, for every unit of a `zrust-codegen` run:

| value | what happens |
| --- | --- |
| `auto` (default) | zjit for an unoptimized object (`-C opt-level=0`, `--emit=obj`); LLVM for anything optimized, for `--emit=llvm-ir`, and for a unit zjit refuses |
| `llvm` | LLVM for every unit, as before T18 |
| `zjit` | zjit for every unit; a unit zjit refuses, or an optimized one, is an error naming the reason |
| `zjit-debug` | strict ZJIT for dev/test and LLVM for release/bench |

Any other value is an error. `-O` and release builds therefore stay on LLVM unless `ZRUST_BACKEND=zjit` asks for
the impossible, which is refused.

**`zjit-debug`** selects the backend for the entire Cargo profile, including build scripts and
package overrides. The driver uses the profile directory in Cargo's unit output path. A dev or test
unit that requests optimization gets an explicit warning and unoptimized ZJIT code. Unsupported
units stop the build. This includes atomic helpers and cached object inspection. A target
without native support for a required helper or reader fails with a diagnostic, even when
all ordinary units use ZJIT. Release and bench keep their requested optimization on LLVM, even when
assertions are enabled or a package requests level zero. LTO remains unsupported.

Cargo does not pass custom profile ancestry to rustc. Set `ZRUST_CARGO_PROFILE=quick=dev`
for `--profile quick` or `ZRUST_CARGO_PROFILE=ship=release` for `--profile ship`.
An unknown profile fails with a diagnostic. Use a fresh target when changing backend settings,
since Cargo can reuse entire crates without invoking the driver. Standalone rustc uses ZJIT at
optimization level zero and LLVM at other levels. Assertions do not select a provider.
Run `zig build test-debug-backend` to exercise the matrix.

**The fallback is per codegen unit.** zjit compiles a whole unit or nothing: the first construct it cannot compile
refuses the unit with a reason that names the function, the block and the statement (`refuse, never approximate`),
and LLVM compiles that unit from scratch. The units of one crate may thus come from both code generators; they
follow the same ABI and link together. `ZRUST_ZJIT_VERBOSE=1` prints, for each unit, `zjit` or
`LLVM, zjit refused it: <reason>` on the standard error.

## Every refusal of a unit

The first refusal hides the others: a unit refused for an atomic may also hold a pass mode zjit refuses, so the first
reasons alone do not say how many units a feature of zjit would move. `ZRUST_ZJIT_VERBOSE=2` makes the lowering go on
past a refusal (`auto` mode; the unit still goes to LLVM, and nothing else changes) and lists, under the usual line,
every refusal of the unit: the function or static, the block and the statement, the source position of the statement
and the ZRMIR it is about, as JSON cut at 160 bytes (`snippet_max` in `src/codegen/zjit.zig`). A refusal outside any
statement (a function's signature, a static, the debug info of the unit) has no block; one of a signature quotes the
pass mode it refused. After a refused statement the lowering goes on with the next one; locals live in frame slots or
in registers of their own, so a statement does not depend on the code of the one before, and the later refusals are
what the lowering would meet with the earlier ones fixed.

```
zrust-codegen: <unit>: LLVM, zjit refused it: `<function>`: bb4[0]: the intrinsic `atomic_load` is not supported by zjit
zrust-codegen: <unit>: refused 1/3 in `<function>` bb4[0] at <file>:4321:23: the intrinsic `atomic_load` is not supported by zjit
zrust-codegen: <unit>:     zrmir: {"call":{"func":{"constant":{"ty":80,"value":{"zero_sized":{}}}},"callee":{"intrinsic":{"name":"atomic_load",...
zrust-codegen: <unit>: refused 2/3 in `<function>`: passing `[u8; 3]` in registers of mixed kinds is not supported by zjit
zrust-codegen: <unit>:     zrmir: {"cast":{"pad_i32_count":0,"prefix":[],"rest_offset":null,"rest":{"unit":{"kind":"integer","size":3},...
zrust-codegen: <unit>: refused 3/3 in the unit: debug info of line directives alone is not supported by zjit
```

[`scripts/zjit_coverage.py`](../scripts/zjit_coverage.py) reads such output on standard input (a Cargo log, or the
standard error of a `zrust` build) and prints the units on zjit and on LLVM and zjit's share, the first refusals by reason, and from level 2:
every refusal by reason, the units that have each reason, how many units have one, two or more distinct reasons, and
the units each reason alone keeps on LLVM, which fixing it would move to zjit, and the crates each reason is found in
and alone keeps from being all zjit's (a unit's crate is the first part of its file name). A reason is the refusal with its names
(types, symbols, files) replaced by `_`; kinds (an intrinsic, a cast, an operator) stay, and the atomic and SIMD
intrinsics are one reason each. `--json` prints the same as JSON, and `--min-coverage <percent>` fails below a share. For a complete level-2 refusal inventory,
`--require-full-refusals` rejects missing, partial, or orphaned sequences; estimates of fixes count only complete
observations. Repeated unit names in concatenated logs count as distinct observations. Coverage is of reported
units only: LLVM-only optimized paths or reused objects may not emit a unit line. It is not a native-only proof.

```sh
ZRUST_ZJIT_VERBOSE=2 cargo test -p tokio --features full --lib --tests --no-run 2> build.log
scripts/zjit_coverage.py < build.log
```

## Provider accounting (T25)

`ZRUST_BACKEND_AUDIT=1` prints one versioned summary per `zrust-codegen` process on stderr. `units` counts
input modules; `native` counts successful native object emission; `cache` counts object-cache hits.
`llvm_load` counts provider load attempts, `llvm_compile` requests (including optimized builds, direct
LLVM and fallback), `llvm_helpers` object-generation requests, `llvm_inspect` calls to inspect old/cached
helpers, and `llvm_version` version requests. These count attempts, not only successes. `success=1` is set
only at normal successful codegen completion; failed or check-only invocations cannot pass the native gate.

```sh
# For a direct, known-size scratch fixture: save the complete stderr log and require the original command to exit zero.
ZRUST_BACKEND=zjit ZRUST_BACKEND_AUDIT=1 zig-out/bin/zrust build tests/run-pass/hello.rs 2> build.log
mise run backend-audit -- --require-native < build.log
```

When independently known, pass `--expected-processes` and `--expected-units` to catch missing summaries.
For Cargo use a new isolated target, no `ZRUST_OBJECT_CACHE`, `-vv` for compiler stderr, and verify the build
exit status. This gate does not cover CGUs rustc reuses without starting `zrust-codegen`, JIT runner or linker
work; it is not a whole-build proof. Current cache identity and atomic helper services may still load LLVM
in strict native mode. Treat that as measured evidence of an unmet requirement, not an expected success.
Keep real incremental parity tests separate from this cold audit. For a decisive negative test, run the isolated
`zrust-codegen` executable copied without its LLVM library (as in `addLlvmOnDemandTests` in `build.zig`).

For a bounded first baseline after building the checkout, run
`mise run bench-backend-audit -- --out /path/to/new/scratch-directory`. It compares eight small native,
mixed, optimized, strict-refusal and atomic-helper cases; successful candidates execute and compare with
pinned stock rustc. Raw build/run logs and per-case accounting are retained. An expected refusal is not
native parity; no Tokio or full compiler workload runs in this fixture harness.

## How a body is lowered

As in `function.zig`, but on zjit's IR: a local lives in a frame slot, every use loads it into a virtual register
(an integer extended as its type is signed or not, or an `f32`/`f64`), and every store writes it back with the width of
its type. Larger values are bytes, copied by loads and stores up to 64 bytes and by `memcpy` beyond. What zjit has
no instruction for is built from the ones it has: unsigned 64-bit division and remainder, overflow checks, float
negation (the sign bit), float remainder (`fmod`/`fmodf`), saturating float-to-integer casts, `u64` to float, and
`switch` (a chain of comparisons). Statics, constants and anonymous allocations are data symbols with relocations;
a symbol that may be defined elsewhere is reached through the GOT, an internal one directly. Linkage and visibility
map onto global, local, weak and hidden symbols.

**Locals in registers.** A local of a type that one register holds (an integer of at most 64 bits, a boolean, a thin
pointer, an `f32` or an `f64`, with no padding) that the body only reads and assigns is no memory: it is a virtual
register of its own (`registerLocals` in `zjit/body.zig`). The register holds what a load of the local's memory would
give, so the narrowing of a store and the extension of a load are an `and` or a pair of shifts. A local stays in a
slot when anything borrows it or takes a raw pointer to it, reaches into it (a field, an index, a downcast; a place
behind the pointer it holds reads it and is fine), reads its discriminant or length, drops it, transmutes into it, or
writes it from inline assembly; when a cleanup block names it; when nothing assigns it; when it is the tuple of a
`rust-call` argument, or an argument or result passed in anything but one register of its kind. A function that calls
`catch_unwind` keeps every local in a slot: its landing pad goes back into the body, and zjit lets no register be live
into a landing pad (`ir.Func.checkPads`). Without this every use of a local is a load and a store: zjit does not
optimize a function compiled into an object (`opt.optimize` leaves a function that `needsObject` as it is), so nothing
else takes a loop counter out of memory. An access to such a local that is not a whole read or write is a bug in
`zrust-codegen`, reported as an inconsistent ZRMIR.

The result and overflow flag of a checked operator (`AddWithOverflow` and the like) are kept the same way, in two
registers, when the pair is only written by the operator and read field by field.

**Branches on a comparison.** When the last statement of a block assigns a comparison of integers, booleans or
pointers to a local that only the `switchInt` or `assert` ending the block reads, no boolean is made: the terminator
branches on the comparison itself (`fusible`). The same holds for the overflow flag of a checked operator kept in
registers that only the `assert` after it reads, which is how every `+`, `-` and `*` under overflow checks ends. A
boolean that is made is still a branch to a 1 or a 0 (`compare`).

**Intrinsics built in place.** An intrinsic that has a body in `core` is called like any function, except the ones
`lowerWithoutFallback` builds itself, the way LLVM does at every optimization level: `cold_path` (nothing),
`is_val_statically_known` (false), `integer_min` and `integer_max` (a branch), `disjoint_bitor` (an `or`),
`rotate_left`, `rotate_right`, `unchecked_funnel_shl` and `unchecked_funnel_shr` (shifts: the shift by the whole width
that a shift by 0 needs is made as one by 1 and one by the rest, since targets differ on it),
`select_unpredictable` (a branch, both values read before it), `typed_swap_nonoverlapping` of at most 64 bytes
(loads and stores of a register's worth) and `sqrt` of `f32` and `f64` (the C library's). Of another type (a 128-bit
integer, `f16`, a larger swap) the body is called as before, so none of them makes a unit refused.

**`#[inline(always)]` callees lowered in place.** LLVM runs its `AlwaysInliner` at every optimization level, and
rustc gives an `#[inline(always)]` function a copy in the unit of each caller even at opt-level 0 so that LLVM can.
zjit does the same with that copy (`inlinable`, `lowerInlined`): the body of a callee marked `always` (or `force`)
that the unit defines is lowered where the call is, in a `Frame` of its own. Its arguments are written to its own
locals, which `registerLocals` of its body keeps in registers or slots. Its blocks are labels of the caller's
function (`blockRef`). Its `return` writes the call's destination and goes to the call's target. A call in it that
unwinds and leaves that to its caller does what unwinding out of the call did (`unwindingOut`). Its instructions
are at the position of the call, as code that MIR inlined is. A callee is called rather than inlined in these cases:
it is not to be optimized; it has target features of its own; it is passed its caller's location; it has cleanup
blocks or calls `catch_unwind` (a landing pad of its own); it is already being inlined further out (recursion); it
is more than `inline_depth_max` (8) calls deep; or its body has more than `inline_statements_max` (256) statements.
rustc's own MIR inliner cannot do this at opt-level 0: it runs before monomorphization, where the `T::lt` that
`core`'s sort calls is not yet a function.

**No text in between.** `lower` in `zjit/body.zig` builds the function zjit compiles (`ir.Func`) through zjit's own
builder: `addBlock` and `emit` for the instructions, `addSlot` for the frame, `symbol` for what is called or addressed,
`addLoc` for source positions. `Module.addFunc` then compiles it. A body used to be written as zjit's text IR and read
back by `ir.parse`, which was the largest single cost of the code generator (see "Profiling the code generator" in
[`BENCH_TOKIO.md`](BENCH_TOKIO.md)).

- **Jumps.** A block may be jumped to before it is written, so until the body is done a jump holds a reference
  (`Ref`): the kind of block (a label of the lowering, a MIR block or a landing pad) and its index. `Blocks` notes the
  block of each reference as it is written, and `Blocks.resolve` puts the block in every jump at the end. Blocks are
  kept in the order they are written, and named by kind and index (`z3`, `b0`, `p1`) where the IR is printed.
- **The same functions as from the text.** The personality routine of a function with landing pads is its first
  symbol (`personalityFirst`), and the others follow in the order they are first used. What the text could not hold
  is refused as before, as a bug in `zrust-codegen` with the IR printed: a displacement or an addend outside 32 bits,
  a slot of 4 GiB or more, more than `ir.max_text_vregs` registers, a jump to a block that is never written, a block
  written twice (`Rejection`). The objects are byte for byte the ones the text path made.
- **Where text remains.** The two shims (`entry` and the allocator shim) are a few lines of text each (`define`). A
  failure quotes the IR as text, printed from the built function only then (`Func.print`). That is why a symbol name
  with white space or `#` and a source path with a space, a tab, a comma or a quote are still refused (`Unit.named`,
  `checkPath`): the printed IR has to read back as what was compiled.

There is no switch. To test it: `zig build test` runs the unit tests of `Blocks`, `personalityFirst`, `Access` and
`Ref` in `zjit/body.zig` (the first also prints the built function, reads the text back and compares), and every
program of `tests/run-pass` built with zjit goes through this path.

## Memory and time of a unit

**An arena per item.** A unit is lowered one static or function at a time (`lowerItem` in `zjit.zig`). Each item gets
a scratch arena that is reset when the item is done. That arena holds zjit's IR of its body and what zjit's compiler
allocates for it. The object (`object.Module`) copies whatever it keeps, and a refusal or the
diagnostic of a failed item is copied to the unit's arena (`Unit.keep`) before the reset. The scratch arena keeps up to
`item_retained_bytes` (64 MiB) for the next item: many small functions then cost one allocation, and one huge function
does not hold its memory for the rest of the unit. Before this, a unit kept the garbage of every function until it
ended. On tokio's largest unit (`rt_common`, 118 MB of binary ZRMIR) that was 572 MB at one thread and 1.29 GB at
twelve. It is now 228 MB and 421 MB.

**A source position only where it changes.** With debug info, `locate` (in `zjit/body.zig`) gives each statement's
position to `Lines`, and a `loc` is written before the statement's first instruction (`flushLoc`). Nothing is written
when the statement has no instructions, or when its position (file, line, column) is the one the instructions before
it already have. A block starts without a position, because the block written before it need not run before it.
This is how LLVM emits line-table rows: zjit makes a row of every `loc`, and an address now maps to the same file, line
and column as before, with about 17% fewer rows. `tests/run-pass/line_tables.rs`
compares lines and columns with stock rustc. A unit test of `Lines` covers each rule.

Neither has a switch: both are always on, and the objects they make are the same as before, or only the line table is
smaller. To measure them, see "Profiling the code generator" in [`BENCH_TOKIO.md`](BENCH_TOKIO.md).

## What zjit refuses

A unit with any of these goes to LLVM (or fails under `ZRUST_BACKEND=zjit`):

- Atomics and fences (zjit has no atomic instructions), `f16` and `f128` (no instructions and no ABI for them),
  inline assembly other than comments-only register blocks (tied outputs take their inputs; one that is not `pure,
  nomem` is a compiler barrier, written as the call of the single-thread fence helper that `compiler_fence(SeqCst)`
  calls, so it needs `--helpers`) and LLVM intrinsics other than the three below. Direct SIMD ABI is supported only on Apple ARM64
  for exact 16-byte 4×32 and 2×64 integer/float vectors, the integer vectors of 8×8, 1×64, 4×16 and 2×32 lanes
  (8 bytes) and of 16×8 and 8×16 lanes (16 bytes), in C and Rust calls and signatures, also beside a result in memory
  or in a pair (`tests/support/vector_abi_caller.rs` checks both directions against stock rustc). Other vector layouts
  are refused.
- SIMD intrinsics other than those built from scalar operations (below); vectors of more than 64 lanes or of
  lanes that are not 8, 16, 32 or 64 bits (`f16` and `f128`
  included); a `simd_shuffle` whose indices are not a constant; funnel shifts, gather and scatter, and LLVM
  target intrinsics other than the two NEON byte operations below. Direct vector ABI outside the Apple ARM64
  shapes named below is still refused, including a call that passes a vector of some other size.
- Intrinsics without a body other than `abort`, `assert_inhabited`, `bitreverse`, `black_box`, `bswap`, `caller_location`, `catch_unwind`,
  `compare_bytes`, `copy`, `ctlz`, `ctpop`, `cttz` (and their `_nonzero` forms), `ptr_offset_from` (and `_unsigned`),
  `size_of_val`, `align_of_val`, `volatile_load`, `volatile_store` (and their `unaligned_` forms) and `write_bytes`; one with a body in `core` is called or built in place (see
  "Intrinsics built in place").
- `cast` pass modes of mixed register kinds (an integer and a float in one value), a C struct returned in three or
  four registers (`struct { float a, b, c; }` on AArch64; zjit returns at most two), C-variadic functions, calling
  conventions other than C and Rust (calling `cold` and `preserve_*` functions works).
- On Apple's AArch64, packed named stack arguments are supported only for exact direct scalars with known natural
  size/alignment (including bool and signed/unsigned 8/16/32-bit integers) and for the halves of Rust ABI scalar
  pairs, each at its own scalar's size and alignment (`tests/support/wide-pair-abi.sh` checks `&str`, `Option<u32>`,
  `(bool, u16)`, `Option<i8>` and `(f64, u32)` halves on the stack against stock rustc), and for a cast to one
  integer register, in the slot of that integer rounded up to a power of two (`i24` and `i32` in 4 bytes, `i48` in 8;
  the same script checks Rust ABI arrays and structs of 2 to 7 bytes, `darwin-packed-named.sh` a C struct passed as
  `i64` from and to Clang), and for a cast to several words or floats, one after another at their own alignment.
- A 128-bit integer past the argument registers, and a Rust ABI pair of one and a float, anywhere but on Apple's
  AArch64. There the integer goes on the stack whole, at a multiple of 16 bytes, and the float in a floating-point
  register (`tests/support/wide-pair-abi.sh`); only one after a vector on the stack is refused.
- Casts between pointers and 128-bit integers; a `size_of_val` of a struct that ends with an `extern type`.
- A register live into a landing pad (zjit's `PadLiveIn`): zrust keeps every local in a slot, so this is rare.
- Thread-local storage models other than general and local dynamic (`-Z tls-model=initial-exec`, `local-exec`,
  emulated): zjit reaches a thread-local only with the call of the dynamic models.
- Link sections other than the loader's initializers, `#[used(linker)]`, protected visibility, extern-weak linkage,
  `-C debuginfo` with line directives only and DWARF versions other than 4. An array of function pointers in
  `__DATA,__mod_init_func` (Mach-O) or `.init_array` (ELF), as the `ctor` crate places them, is written to that
  section (`tests/run-pass/initializers.rs`); anything else there is refused (`tests/zjit-refusals/initializer_data.rs`).

What zjit compiles since T20, with the features of pyrlyn/zjit#88 (indirect calls, pair and in-memory results,
stack arguments), #89 (unwind tables), #94 (line tables) and #95 (thread-local storage):

- **Unwinding.** Every call that may unwind has a landing pad: `cleanup` blocks run and `resume` goes on with
  `_Unwind_Resume`, a `terminate` edge ends in the panic it names, and `catch_unwind` catches with
  `rust_eh_personality`. zjit writes `.eh_frame` with LSDAs on ELF and compact unwind on Mach-O.
- **Results in memory** (`sret`: `x8` on AArch64, the first argument on x86-64) and **pairs of scalars** in two
  registers, either way, also of mixed kinds (an integer and a float).
- **C structs in several registers**: two words in integer registers, and on AArch64 a struct of up to four `f32` or
  `f64` in as many floating-point ones (on x86-64 one such register). On AArch64 a struct that does not fit the
  registers left goes on the stack whole and leaves them unused (`tests/support/aggregate_abi_callee.rs`, both
  directions against stock rustc; Clang in `darwin-packed-named.sh`). Structs of several `f32` on the stack are refused
  anywhere but on Apple's AArch64.
- **Calls through a function pointer or a vtable**, drops through a vtable, `Box<dyn FnOnce>` called by value.
- **Arguments on the stack** beyond the registers, both for calls and for the function's own parameters, up to 64
  registers' worth (zjit's `max_args`; `tests/run-pass/many_args.rs` has an 18-field constructor of `Option`s and
  calls of 20 scalars). More is refused by name (`tests/zjit-refusals/seventy_args.rs`).
- **128-bit integers**: two halves in memory, add and subtract with the carry, compare, shift, multiply and divide
  through compiler-rt (`__multi3`, `__udivti3`, ...), checked and saturating operations, casts to and from 64-bit
  integers and from and to floats (`__fixdfti` and the like, behind the checks that make Rust's casts saturate),
  bit counts and `bitreverse` from those of the halves, `switch` on them, passed in two registers (an even pair on
  AArch64, but the next two whatever their numbers on Apple's AArch64, as rustc does there;
  `tests/run-pass/wide_args.rs` checks both directions against LLVM). A Rust ABI scalar pair with one or two 128-bit
  halves (`Option<i128>`, `(u128, u128)`, `(bool, u128)`) passes each half as rustc does, on Apple's AArch64 and
  x86-64 Linux (`tests/run-pass/wide_ops.rs`, and `tests/support/wide-pair-abi.sh` against stock rustc objects).
  An enum whose tag is a niche of a 128-bit integer (`Option<NonZero<u128>>`) is read and written in both halves
  (`tests/run-pass/wide_niche.rs`).
  The discriminant of a `repr(i128)` or `repr(u128)` enum is its whole tag (`tests/run-pass/wide_discriminant.rs`).
- **Volatile reads and writes** (`read_volatile`, `write_volatile`, `unaligned_volatile_load`/`_store`): zjit's
  `volatile` loads and stores, which happen once, in program order, as one access of their width, and which zjit's
  optimizer never merges, moves or drops. As in rustc, a scalar is one access and a pair one access of each half;
  any other value (an aggregate, a 128-bit integer) is copied in pieces of 8, 4, 2 and 1 bytes with the volatile
  side's pieces volatile (LLVM may lower the volatile `memcpy` rustc makes of it so), inline at any size.
  `volatile_copy_memory`, `volatile_copy_nonoverlapping_memory` and `volatile_set_memory`, whose length is known only
  at run time, are still refused (`tests/zjit-refusals/volatile_set_memory.rs`).
- **SIMD, from scalar operations.** A vector lives in memory and is in a register only where a call passes it, so an
  intrinsic zjit has no vector form for is built from loads, scalar operations and stores, on every target:
  `simd_eq`, `simd_ne`, `simd_lt`, `simd_le`, `simd_gt`, `simd_ge`, `simd_and`, `simd_or`, `simd_xor`, `simd_add`,
  `simd_sub`, `simd_mul`, `simd_div`, `simd_rem`, `simd_neg`, `simd_shl`, `simd_shr`, `simd_cast` and `simd_as`
  between integers, `simd_saturating_add`, `simd_saturating_sub`, `simd_splat`, `simd_extract`, `simd_insert`,
  `simd_shuffle`, `simd_bitmask`, `simd_reduce_all`, `simd_reduce_any`, `simd_reduce_add_ordered`,
  `simd_reduce_add_unordered`, `simd_reduce_mul_ordered`, `simd_reduce_mul_unordered`, `simd_reduce_min`,
  `simd_reduce_max`, `simd_reduce_and`, `simd_reduce_or`, `simd_reduce_xor` and `simd_select`, for integer and
  pointer lanes of 8 to 64 bits and up to 64 lanes, a power of two or not. The same arithmetic, comparisons,
  `simd_neg`, `simd_fabs`, `simd_minimum_number_nsz` and `simd_maximum_number_nsz` run on `f32` and `f64` lanes
  (a true comparison lane is still all ones). `simd_cast` and `simd_as` between those floats and integer lanes use
  the scalar conversion: `simd_as` saturates and turns NaN into 0, as Rust's `as` does, and `simd_cast` does the
  same, which is one permitted result where the value is out of range. `minimumNumber` / `maximumNumber` keep one of two equal lanes,
  which the intrinsic allows, and a NaN loses to a number. Equality, the bitwise operations,
  `simd_splat`, `simd_bitmask`, the reductions and the runs of a `simd_shuffle` take a register of lanes at a time
  (eight byte lanes in one 64-bit operation); the others take a lane at a time. A lane of a mask is true by its sign
  bit, as in rustc's own code generators. The lanes are those of the layout where it is a vector and those of the
  type where it is not: rustc lays `std::simd::Simd<u8, 3>` out as three bytes, an aggregate without the padding of a
  vector, and such a vector is in memory lane after lane like any other (`simd` of an `adt` in the ZRMIR;
  `tests/run-pass/simd_odd_lanes.rs` for the LLVM lowering of the same). The register forms of Apple's AArch64 are used where they apply and fall
  back to this where they do not. On AArch64 the LLVM intrinsics `llvm.aarch64.neon.umaxp.v16i8` (`vpmaxq_u8`),
  `llvm.aarch64.neon.tbl1.v16i8` (`vqtbl1q_u8`) and `llvm.aarch64.neon.sqdmulh` of `v4i16`, `v8i16`, `v2i32` and `v4i32`
  (`vqdmulh(q)_s16` / `_s32`, which zmij writes digits with) are built the same way. `tests/run-pass/simd_lanes.rs`,
  `tests/run-pass/neon_bytes.rs` and `tests/run-pass/neon_d_vectors.rs` compare every one with the operation done on
  arrays. With these a build of tokio's
  tests has no codegen unit left for LLVM (`docs/perf/2026-12-t33-simd-lanes.md`).
- Coroutine states (`async fn`), trait objects after other fields (aligned at run time from the vtable), equality of
  wide pointers.
- **Line tables.** Under `-g` every statement and call says its file, line and column (`loc`), and zjit writes DWARF 4
  `.debug_line` with a compile unit and a subprogram per function. A call is on the line of its callee (as in the LLVM
  lowering); code that MIR inlined has no frame of its own and is on the line of the call that brought it in. There are
  no variables and no types, as with LLVM. Backtraces and debuggers see the same file, line and column as with LLVM.
- **Thread-local statics.** A thread-local static is a TLS variable with its initial value (`.tdata` on ELF, a TLV
  descriptor and `__thread_data` on Mach-O), pointers in that value included. `thread_local_ref` is zjit's `tlsaddr`,
  asked for where it is used: a call of the TLV thunk on Mach-O, `__tls_get_addr` on ELF x86-64, a TLS descriptor on
  ELF AArch64. A thread-local static of another crate is reached the same way.

- **Atomics.** zjit has no atomic instructions: an atomic intrinsic becomes a call of a helper that does that one
  access, named for what it does (`__zrust_atomic_xadd_32_acquire`, `__zrust_atomic_cxchg_64_acq_rel_acquire`, ...).
  `zrust-codegen --helpers <file>` writes the helpers the units of the crate called into one more object of
  the crate (`src/codegen/atomics.zig`), weak/`linkonce_odr` and hidden, so that the crates of a program may each have
  the same one. On Apple AArch64, `atomics_native.zig` writes complete sets containing only aligned 8/16/32/64-bit
  loads/stores, fences, or wrapping fetch-add/sub without LLVM, using baseline Armv8 LDR/STR, LDAR/STLR, full
  DMB ISH, LDXR/LDAXR + STXR/STLXR retry loops and leaf compact unwind. The RMW returns the old value, uses
  only caller-saved registers, and does not depend on optional LSE instructions.
  The existing external helper call is a compiler barrier; the single-thread fence is a leaf return. Acquire loads
  and fences may be stronger than LLVM's target-specific LDAPR / DMB ISHLD. If *any* helper is unsupported (e.g. CAS or
  another RMW, or another target), the entire helper object still goes to LLVM. Cached/reused object inspection may
  still load LLVM; this is not complete provider independence. Every helper takes and returns 64-bit integers and truncates or zero-extends inside; a compare-exchange
  returns what was in memory and the caller compares it with what it expected (a weak one is the strong one).
  Loads, stores, exchanges, the arithmetic and bitwise read-modify-writes, `max`/`min` in both signednesses, both
  compare-exchanges and both fences are covered, for 8-, 16-, 32- and 64-bit accesses, volatile loads and stores
  included; 128-bit atomics stay refused. Without `--helpers` atomics are refused as before.
- **Odd-sized integers** (3, 5, 6 and 7 bytes, as a single scalar unit of a pass mode) are passed in the next
  power-of-two register; `raw_eq` is `memcmp`; `arith_offset`, `saturating_add` and `saturating_sub` are lowered
  inline.
- **Over-aligned locals** (more than 16 bytes of alignment, as tokio's cache-padded types) get a larger slot whose
  address is rounded up where it is used: kept in a register, it would be live into the function's landing pads,
  which zjit refuses (the unwinder restores only the frame).

## Strict Cargo builds on Apple Silicon

After `mise run build`, run these commands in the Rust workspace. Point
`zr` at the installed driver. No linker flags need to stay in the shell.

```sh
zr=/absolute/path/to/zrust/zig-out/bin/zrust
ZRUST_BACKEND_AUDIT=1 "$zr" cargo run
"$zr" cargo test --lib --tests
"$zr" cargo build --release
"$zr" cargo bench --no-run
```

The Cargo entry uses the pinned nightly. Dev and test select `zjit-debug`
for the whole graph and pass an explicit Apple Silicon target. Target
crates use dynamic std and executable targets use the native runner. Host
tools keep their normal linker. Standard release and bench use LLVM and
the ordinary Cargo layout. For custom profiles or cross compilation use
the lower-level `RUSTC` interface above.

Dev outputs live under `target/zrust-<key>/aarch64-apple-darwin/debug`
from the invocation directory. Set `CARGO_TARGET_DIR` to change the parent.
The key includes the target, nightly pin and the paths and contents of the
driver, shim, code generator and runner. Replacing or moving them starts
a fresh graph. This isolates host tools too, even if Cargo would have
declared an existing LLVM crate fresh. Cargo fingerprints flags, features
and dependencies within that graph. The shim checks the backend identity
before it takes rustc work products. The default here keeps incremental
compilation wherever Cargo requests it. `ZRUST_INCREMENTAL` can override it.

Keep the installed tools, archives and launcher's adjacent files available
when running an output. The runner supports the Mach-O inputs described
below. Use a clean shell without overrides for the linker or compiler.
A build script can invoke its own compiler or native tools independently.
Cargo can replay cached audit lines. Use `ZRUST_CACHE_VERBOSE=<file>` to
distinguish live shim activity from replay.

### Metadata before the functions

rustc writes into a library's metadata which generic functions the library has compiled, so that the crates above call
those instead of compiling their own. It knows the list only once it has collected every function, and Cargo starts the
crates above when the metadata is there, so along a chain of crates each collection delays all that follow. For a
library that only other crates link (`rlib`), strict debug writes the metadata with an empty list. The list follows in
a file beside it, `lib<crate>-<hash>.zrgenerics`, and a crate above reads it when it collects its own functions
(`shim/src/early_metadata.rs`).

- The library holds a lock on the file until the list is written, and a crate above waits for it. The system drops the
  lock when the process ends, so a library that fails holds nobody up.
- A list that is missing or cut short counts as empty: the crate above compiles the functions itself, under names of
  its own. Stock rustc, which does not know the file, does the same.
- rustc's hash of the metadata does not cover the list. The list is therefore read in every incremental session, and
  the driver checks it separately before restoring a dependent.
- `ZRUST_GENERICS_IN_METADATA=1` goes back to rustc's own way. Use a fresh target when changing it.

### Reusing a dependent in strict debug

Cargo still schedules every dirty unit. For the pinned native dev layout, `zrust-rustc` keeps a single successful
result beside the unit's `out/`, which Cargo clears before the next invocation. This includes dep-info, the library
or native launcher and its JIT inputs, and rustc messages. The local copies are hard links. A prepared set carries
the records of the libraries it keeps. It still excludes the program package.

The shim rewrites the two crate hashes before rustc's metadata notification. A refusal before writing leaves rustc's
hash. Any write error stops the compiler before notifying Cargo. The driver forwards diagnostics as rustc runs and
writes an interface record only after successful exit. A reader waits on the producing wrapper's lock before checking
the metadata and versioned generic list against this record. Each dependency key includes the crate hash, the complete
list digest and the keys below it. A binary also checks the input archive against the producer's digest. The launcher
continues to read the **current** archives at their original paths.

The key includes the working directory, rustc arguments before automatic thread selection, the tool namespace,
frontend file stamps and the environment. Jobserver descriptors, `_` and the benchmark log directory `LIVE` are
excluded unless tracked in dep-info, in which case the unit is ineligible. Source checks require a BLAKE3 checksum
from rustc for every file in the dep-info rule. Unsupported paths, extra outputs, native link inputs and missing
records can prevent reuse. As with Cargo, undeclared inputs of build scripts and procedural macros are outside this
check. Keep the local target and prepared store trusted.

A hit checks the saved files in a staging directory before renaming it into place. It replays diagnostics and artifact
notifications, omitting backend audit lines. Incremental sessions are left to rustc. Set `ZRUST_REUSE_VERBOSE=1`
for hits and miss reasons. Cargo can repeat old output for fresh units. Use the live compiler count from
`mise run bench-reuse` for measurements.

A local edit can reject a record by checking its authenticated dep-info before staging the old archive.
For a launcher with eight or more distinct library paths, the driver can check inputs in parallel.
Reading the first 40 metadata bytes can reject an interface early. A hit still requires the full checks
above. The driver checks a matching pair of archive and metadata paths together and folds the results
in argument order. On a miss it can check the dependencies while rustc runs, holding shared producer
locks through publication. A failed check prevents recording. Small input sets, dynamic libraries and
low descriptor limits use serial checks. The [API edit measurements](perf/t55/api/results.md)
compare both default layouts against main using `mise run bench-layout -- --candidate fixed`.

#### Optional layout for small dependents

Set `ZRUST_REUSE_COMPACT=adaptive` to try four codegen units on a strict native debug miss.
This experiment uses a distinct Cargo target and prepared set. Its extra compiler flag also enters
the unit key, so crossing the size limit cannot restore an output from the other layout. All
dependency and source proofs still apply. The default and release behavior are unchanged.

A candidate library needs an incremental argument, at least one metadata dependency and a
readable Rust root of at most 32 KiB. Explicit unit counts, other external inputs, `OUT_DIR`
or a root containing `mod`, `include` or `macro` keep the ordinary layout. These are conservative
byte checks. A comment can disqualify a small crate and generated code can outgrow a short root.
Use `mise run test-reuse -- --adaptive` for the size boundary and
`mise run bench-layout -- --help` for the three-way graph comparison.

## JIT mode (opt-in)

A test build spends a large part of its time linking: one executable per test file, each with its own copy of the
crate and its dependencies. JIT mode skips the link. It is off unless asked for, and the ordinary object-file path,
`cargo test` included, is unchanged by it.

How to turn it on (what `scripts/bench_tokio.py zrust-jit` does):

    RUSTC=zig-out/bin/zrust-rustc CARGO_INCREMENTAL=0 \
    RUSTFLAGS="-Z tls-model=emulated -C prefer-dynamic -C linker=$PWD/zig-out/bin/zrust-jit-ld" \
    cargo test --target aarch64-apple-darwin ...

`--target` keeps the flags away from build scripts and proc macros, which Cargo and rustc run themselves as normal
programs. Debug info follows the profile as usual (`debuginfo=2` in Cargo's dev profile); the benchmark adds
`-C debuginfo=0` because it measures speed.

How it works:

- **Compilation** is the same. The runner places native Mach-O thread-local variables (`__thread_vars`) itself, so
  `-Z tls-model=emulated` is no longer needed; it is still served. With it each thread-local takes LLVM's emulated
  form: the control variable is `__emutls_v.<name>` = `{size, align, index, template}`, the read-only template is
  `__emutls_t.<name>`, and an access calls `__emutls_get_address(&control)` (`src/codegen/globals.zig`). zjit refuses
  the emulated model, so with the flag a unit that touches a thread-local goes to LLVM.
- **The "link"**: `zrust-jit-ld` is the same binary as `zrust-jit` under another name. rustc runs it as the linker.
  It links nothing. It keeps the program's own objects next to the output in `<exe>.jit/` (hard links, so rustc
  deleting its copies does not lose them and the debug info stays inside them), records them, the archives (rlibs)
  and the dynamic libraries (`std`'s, `-l`, `-framework`) in `<exe>.jit/manifest`, and writes in place of the
  executable a two-line shell launcher: `exec zrust-jit <manifest> "$@"`. The objects are not merged: Apple's
  `ld -r` replaces their DWARF with a debug map that points at the objects rustc deletes.
- **Running**: `zrust-jit` is a small linker of its own (`src/jit/`); it does not use LLVM, and its executable links
  only `libSystem`. It loads the dynamic libraries (`dlopen`, global), maps the program's objects and archives
  read-only, adds the objects and then only the archive members that define a symbol still undefined (as `ld` does),
  and takes the rest from the loaded libraries (`dlsym`). It lays everything out in one image of zjit's executable
  memory (`JitImage`: code, stubs, constants and `__eh_frame`, then GOT, data, the thread-local template and
  zero-fill) and applies the arm64 relocations: branches (through a stub when the target is in a library), page and
  page-offset pairs, GOT loads, pointers, differences and thread-local accesses. It builds one `__unwind_info` for the
  whole image from the objects' compact unwind entries (DWARF-mode entries for functions with only an FDE) and hands
  it with `__eh_frame` to libunwind (`__unw_add_find_dynamic_unwind_sections`). Then it runs the static constructors
  (`__mod_init_func`) and calls `main` with the program's arguments. Mapping and parsing the inputs (every object
  member of an archive among them, since a program loads most of them), hashing the names they define, and copying
  and relocating the sections run on up to 8 threads; the inputs are still added, and archive members still loaded,
  in the order above ([T45](perf/t45/runner-link.md)).
- **Thread-locals**: each native one is a TLV descriptor whose thunk is the runner's: like dyld's `tlv_get_addr`, it
  keeps every register but `x0` and returns this thread's copy, made from the template on the thread's first access
  and freed by a pthread key destructor when the thread ends, after the variables' own destructors (pthread runs
  key destructors in creation order, and dyld's key for `_tlv_atexit` is older). The runner also defines
  `__emutls_get_address` for emulated ones: per-thread tables, a copy allocated on first use from the template. A
  thread-local of `std` that the program names (a generic of `std` instantiated in it) is a native one in `std`'s
  dylib: `dlsym` gives its descriptor, and an emulated control variable for it is made on demand.
- **Process**: before calling `main` it points the C runtime's `argc`/`argv` (`_NSGetArgc`/`_NSGetArgv`) at the
  program's own, so `std::env::args` sees the program's arguments. It sets `ZRUST_JIT_MANIFEST`, so a program that runs
  itself again through `std::env::current_exe` (which names `zrust-jit`) is run again, not mistaken for a manifest.
  A launcher unsets it first: a test that starts the package's binary (`CARGO_BIN_EXE_*`) would run itself instead.

What is on disk and what is in memory: the objects and rlibs are written by rustc as always. The JIT mode keeps the
objects of each test program (hard links, no extra space) and a manifest, and drops the linked executable. The machine
code of a run is relocated and mapped only in the runner's memory: no executable file of it ever exists. A large
program's image is also kept on disk (below).

### The stored image

A program of 32 MiB or more is linked once, and later runs start from the result (`src/jit/image.zig`). For
rust-analyzer that is 32 ms a start against 117 ([T72](perf/t72/results.md)).

- **The files.** `image` is the first link: code, data, and tables of what they refer to. It stays as it is until the
  next full link. `patch` holds what the edits since then put on top, and each edit writes it anew. They are in
  `<exe>.jit/`; under Cargo, which empties a unit's `out` directory before each build, in a directory of that name
  beside `out`. `cargo clean` removes them. For rust-analyzer they take 111 MiB, and up to 22 MiB more after an edit.
- **When it is stored.** The first run that links in full leaves only a marker, and the next one that has no use for
  what is there stores the image: a test that runs once per build costs nothing. Storing takes about as long as the
  link, once.
- **When it is used.** The runner is the same file, the machine was not restarted since, and the manifest is the same.
  Inputs are compared by device, inode, size and times, and by their contents if those differ.
- **After an edit** the unit is an input: an object, or an archive with every member loaded from it. The changed
  inputs are linked into the room behind the code and the data, and the references of the others are pointed at them.
  The old code stays, dead. An edit of a very large crate can take longer than a full link: `hir_ty` takes 132 ms
  against 115.
- **What is refused.** A patched program has to be what a full link of the same inputs gives, so whatever depends on
  the order of the inputs or on a file the patch does not read is a full link: a codegen unit that appears or goes, a
  name with two definitions (weak copies in every crate aside), one that moved between crates or is gone while
  something uses it, a part of an archive that was not loaded before, a common symbol, a crate's first static
  constructor, thread-locals that do not fit where the old ones were, no room.
- **When something is wrong** with the files (damaged, cut short, written by another runner, not writable) the program
  is linked in full. What is read is hashed first; one process writes at a time, into a new file that is renamed.
- **Debuggers.** With one attached, or with `ZRUST_JIT_DEBUG`, the image is neither used nor written.

`ZRUST_JIT_IMAGE` takes words separated by commas: `off` turns it off, `explain` says on stderr what became of the
image and why, `always` stores at the first run and whatever the size.

What the debug path costs a run (T41; the 190 tokio test executables run with `--list`, so each pays the JIT link
and startup and runs no test; median of 3 rounds, Apple Silicon):

| Runner and build | ms per executable |
| --- | ---: |
| before T41: merged object, no registration, `debuginfo=0` | 155–164 |
| separate objects, no registration, `debuginfo=0` | 180 |
| separate objects, registration, `debuginfo=0` | 182 |
| separate objects, no registration, `debuginfo=2` | 189 |
| separate objects, registration, `debuginfo=2` | 197 |

Registering with debuggers costs about 2 ms a run without debug info and 7 ms (4%) with it; the unwind transform
costs nothing measurable. Linking several objects instead of one costs about 20–25 ms a run, about what `ld -r`
cost each build (22 ms per executable), so one build and one run come out even.

`zig build test` checks it on Apple Silicon: `tests/jit/jit_mode.rs` (arguments, thread-locals, drops, re-running
itself) and `tests/support/jit-debug-unwind.sh`, which builds `tests/jit/unwind_dep.rs` as an rlib of 16 codegen
units with `debuginfo=2`, checks that a panic crossing them runs a `Drop` and is caught, and has `xcrun lldb -b` stop
at a source line of the rlib and print a symbolicated backtrace. `tests/support/jit-image.py` compares starts from the
stored image with full links, after 25 kinds of edits, after random ones, with damaged files, with several starts at
once or killed, and through Cargo (`zig build test-jit-image`).

Limitations:

- **Apple Silicon macOS only.** The runner links Mach-O arm64 objects; built for any other host it says so and
  exits. Release builds are not affected: they are linked as always and never use the runner.
- **Debuggers** see the code through the GDB JIT interface. The runner registers one in-memory Mach-O object per
  program object that has DWARF, the shape LLVM ORC's debugger support gives LLDB (its sections at their run
  addresses, its DWARF relocated, stabs for its symbols). It does so only when a debugger is attached at start
  (`P_TRACED`) or `ZRUST_JIT_DEBUG` is set, since it costs time on every run. LLDB reads it on macOS only when asked:

      xcrun lldb -o 'settings set plugin.jit-loader.gdb.enable on' -- zig-out/bin/zrust-jit target/.../deps/foo-hash

  `zrust-jit <launcher>` runs the manifest the launcher names, also on the copy Cargo leaves in `target/debug/`;
  LLDB cannot debug the shell launcher itself, so an IDE that starts the test executable directly does not stop in
  it. Source-line breakpoints resolve once the code
  is linked (a pending breakpoint until then), and backtraces show functions, files and lines of JIT-ed frames.
  rustc's own default outside Cargo, `-C split-debuginfo=packed`, runs `dsymutil` on the launcher, which warns that
  it is not a Mach-O file; Cargo's dev profile (`unpacked`) does not.
- **Process semantics**: `std::env::current_exe` is `zrust-jit`. Programs that re-run themselves work through
  `ZRUST_JIT_MANIFEST`, but tools that inspect the executable file (codesign, `otool`, `dladdr` of the program's own
  code) find the launcher or nothing. Each thread's emulated thread-locals are never freed: their destructors run at
  thread exit in an order the runner does not control. Native ones are freed (see Thread-locals above).
- **Backtraces printed by the program** (`RUST_BACKTRACE`) show `<unknown>` for JIT-ed frames: `std`'s symbolizer
  reads executable files and the runner's code has none. Debuggers show them in full.
- **Size**: the code part of the image must stay within the 128 MiB reach of a branch; a larger program is refused
  with a message.
- **`cargo test` integration**: Cargo runs the launchers like executables (`cargo test`, `--no-run` printing their
  paths, filters, `--exact`, `--test-threads`). Every run pays the JIT link (tens to hundreds of ms per test
  executable) instead of the build paying the linker once, unless it starts from a stored image. Moving `target/` breaks the launchers, because the
  manifest holds absolute paths.

## Tests

- Run-pass programs with the header `// zjit: strict` (37 of the 45, every one zjit compiles alone) are built
  unoptimized with `ZRUST_BACKEND=zjit`, so zjit alone compiles them, then linked, run and compared with stock rustc.
  Among them: `panics`, `panic_in_cleanup`, `panic_in_c_abi`, `panic_abort` (unwinding), `ops` and `casts` (i128),
  `traits`, `closures` and `unsized_drops` (vtables), `line_tables` (DWARF, compared line and column), `thread_locals`. Every other
  run-pass program is built unoptimized in `auto` mode, its units split between zjit and LLVM.
- The object of each strict program is read in full by LLVM 22's `llvm-readobj` (headers, sections, symbols,
  relocations) and `llvm-objdump` (disassembly with relocations): Mach-O arm64 on macOS, ELF x86-64 on Linux.
- Refusals: `ZRUST_BACKEND=zjit` on a program with an atomic names the reason, `auto` falls back on the
  same program, `ZRUST_BACKEND=zjit` with `-O` and an unknown `ZRUST_BACKEND` are errors.
- Lists of generic functions: `tests/support/generics-list.sh` builds three crates with the list in the metadata and
  beside it and finds the same functions in each, edits one so that its list grows and shrinks, and lets one fail.
- Generated programs ([`DIFFTEST.md`](DIFFTEST.md)): `zjit-O0` builds them with zjit alone and compares them with stock
  rustc, `auto-O0` counts the units zjit and LLVM took and why.
- The report of every refusal: `tests/zjit-refusals/many.rs` has refusals in several functions and two in one body;
  built with `ZRUST_ZJIT_VERBOSE=2`, each is listed with its place and ZRMIR, and `scripts/zjit_coverage.py` finds the
  five reasons of its unit.

## tokio

See [`BENCH_TOKIO.md`](BENCH_TOKIO.md#zjit-t20). In short: zjit compiles 90.8% of the units of tokio's test build
(14.8% after T18), all 1,607 tests pass, and the build takes 13.9% less CPU time and 19.3% less wall time than with
LLVM alone, below stock rustc in wall time. Most of the rest is refused for atomics, mixed-register `cast` pass
modes and registers live into landing pads. Counting every refusal (T21, [`BENCH_TOKIO.md`](BENCH_TOKIO.md#every-zjit-refusal-t21)):
7,601 in the 1,058 units left to LLVM, 926 of which have a single reason; atomics alone keep 449 of them there, the
`cast` pass modes (all of them integers of 3, 5 or 6 bytes) 270, registers live into landing pads 90.
