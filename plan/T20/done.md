# T20. More of the unoptimized build on zjit — done

zjit compiles 90.4% of the codegen units of tokio's test build (14.8% after T18), all its tests pass, and the build
takes 14.2% less CPU time and 12.5% less wall time than with LLVM alone. How it works and what is still refused:
[`docs/ZJIT.md`](../../docs/ZJIT.md); the numbers: [`docs/BENCH_TOKIO.md`](../../docs/BENCH_TOKIO.md#zjit-t20).

## What was done

- pyrlyn/zjit#88 (`1445c16`): indirect calls, pair results, results in memory and typed stack arguments.
- pyrlyn/zjit#89 (`c985ee0`) and #93 (`fd05faa`): unwind tables, landing pads and LSDAs; the tests of #89 compiled
  for an architecture the Windows runner cannot build, which #93 fixed.
- pyrlyn/zjit#94: DWARF 4 line tables (`.debug_line`, a compile unit and subprograms) from `loc` positions, with
  columns.
- zrust takes zjit at the merge of #94 (`build.zig.zon`).
- `src/codegen/zjit/body.zig`: landing pads (cleanup blocks, `terminate`, `resume` through `_Unwind_Resume`,
  `catch_unwind`), `sret` and pair returns, indirect and virtual calls and drops, stack arguments, 128-bit integers,
  coroutine states, trait objects after other fields, wide pointer equality, the intrinsics `ctpop`, `ctlz`, `cttz`,
  `size_of_val`, `align_of_val`, `ptr_offset_from`, `compare_bytes`, `assert_inhabited`; `loc` for every statement
  and call. `src/codegen/zjit.zig`: the compile unit of the line tables.

## How it was checked

- `zig build test`: green, with 36 of the 44 run-pass programs built by zjit alone (`zjit: strict`, nine before),
  `line_tables` among them, its backtrace compared line and column. The refusal test now uses a thread-local static.
- tokio: one verbose build for the units and the reasons, all 1,607 tests run and pass; clean builds of stock
  rustc, ZRust with LLVM alone and ZRust with zjit interleaved, three rounds.

## Left as it was

- f16 and f128: zjit has no instructions, registers or ABI for them (`f16` is passed in vector registers, `f128`
  in vector registers on AArch64 and in memory or SSE on x86-64, every operation a compiler-rt call); tokio does not
  use them, and they are unstable in Rust. Not attempted.
- Thread-local storage: feasible, but it needs TLS sections and symbols in both object formats, four access
  sequences with their relocations (Mach-O TLV on both architectures, ELF general dynamic on x86-64, TLS descriptors
  on AArch64) and an access op the register allocator treats as a call. It is a task of its own; 62 of tokio's units
  are refused for it.
- Atomics (477 units of tokio), mixed-register `cast` pass modes (282) and SIMD values stay on LLVM.
