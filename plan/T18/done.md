# T18. A zjit code generator for unoptimized builds — done

An unoptimized codegen unit is compiled by [pyrlyn/zjit](https://github.com/pyrlyn/zjit) instead of LLVM when zjit
can compile all of it, and by LLVM otherwise; `-O` stays on LLVM, `ZRUST_BACKEND=llvm|zjit` overrides the choice.
How it works and what it refuses: [`docs/ZJIT.md`](../../docs/ZJIT.md).

## What was done

- pyrlyn/zjit#86 (merged as `d3b92e2`): relocatable Mach-O and ELF objects for arm64 and x86-64 with relocations,
  symbols (local, global, weak, hidden) and data sections, and the IR they need: floats, frame slots, symbol
  addresses, calls by symbol, narrow loads and stores. A `build.zig.zon` makes zjit a Zig package.
- zrust takes zjit as a dependency pinned to that commit (`build.zig.zon`, the only new dependency, approved).
- `src/codegen/zjit.zig`: statics, allocations and constants as data symbols, linkage and visibility, the C `main`
  and the allocator shim. `src/codegen/zjit/body.zig`: MIR bodies, mirroring `function.zig`.
- `codegen.compile` chooses the code generator (`ZRUST_BACKEND`, per-unit fallback); `ZRUST_ZJIT_VERBOSE=1` reports
  per unit, and the shim passes on what `zrust-codegen` writes to the standard error when it succeeds.

## How it was checked

- `zig build test --summary all`: 409/409 steps, 15/15 tests; `zig fmt --check` is clean; CI on macOS arm64 and Linux x86-64.
- Nine run-pass programs marked `zjit: strict`, `floats.rs` new among them, are built by zjit alone, linked and run;
  their objects are read by `llvm-readobj` and `llvm-objdump`. Refusals and the fallback have their own tests.
- tokio: the test build succeeds and all 1,607 tests pass with zjit on; zjit takes 14.8% of the units, and the build
  takes as long as with LLVM alone, within 1% of CPU time (`docs/BENCH_TOKIO.md`).

## Left as it was

- zjit writes no unwind tables and no DWARF; it has no indirect calls, no two-register returns and no `x8` result
  pointer on AArch64. These keep most of tokio's units on LLVM; they are on the roadmap.
