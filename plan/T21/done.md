# T21. Every zjit refusal of a unit, and a coverage script — done

`ZRUST_ZJIT_VERBOSE=2` lists every refusal of a unit zjit leaves to LLVM, with its place and ZRMIR, and
`scripts/zjit_coverage.py` sums such a log up: [`docs/ZJIT.md`](../../docs/ZJIT.md#every-refusal-of-a-unit). On
tokio's test build: 7,601 refusals in 1,058 units, 926 of them with one reason
([`docs/BENCH_TOKIO.md`](../../docs/BENCH_TOKIO.md#every-zjit-refusal-t21)).

## What was done

- `src/codegen/zjit.zig`: `Refusal`, `snippetOf`, `describeRefusals`; with a list of refusals `compile` goes on past
  a refused item (the debug info, a static, a function, the entry point, an allocator shim) and refuses the unit for
  the first refusal at the end, named as at level 1.
- `src/codegen/zjit/body.zig`: past a refused statement or terminator to the next, past the landing pads; the
  refusal records the block and statement, the source position of the statement and its ZRMIR, or the pass mode a
  signature refused.
- `src/codegen.zig`, `src/codegen_main.zig`: `Options.report`, `Fallback` with the refusals; `ZRUST_ZJIT_VERBOSE`
  is `1` or `2` (`Verbosity`), and level 2 prints the refusals under the unit's line.
- `scripts/zjit_coverage.py`: units and zjit's share, first reasons, every reason with its units, refusals, the units
  it alone keeps on LLVM and the share with it fixed; `--fixed` for several reasons together, `--json`,
  `--min-coverage`.
- A bug the report found: `ctpop`, `ctlz` and `cttz` of a 128-bit integer failed with "the ZRMIR is inconsistent",
  which blames the shim, instead of a refusal (`u128::count_ones` in proptest). Now a refusal.

## How it was checked

- `zig build test`: green, with the new `report every refusal under ZRUST_ZJIT_VERBOSE=2` (`tests/zjit-refusals/many.rs`:
  refusals in several functions, two in one body, and the 128-bit `ctpop`) and the script's count of its five
  reasons; unit tests of `describeRefusals`, `snippetOf` and `Verbosity`.
- tokio: one build with `ZRUST_ZJIT_VERBOSE=2`, units on zjit unchanged (10,503 of 11,561), no crash and no
  "inconsistent" diagnostic left.

## What the numbers say for the next steps

zjit's share of tokio's units with reasons fixed together (`--fixed`), in the order of the plan, each step on top of
the ones before:

| step | reasons fixed | zjit share |
| --- | --- | ---: |
| now | | 90.8% |
| 1 | `cast` pass modes of 3-, 5- and 6-byte integers (zrust only) | 93.2% |
| 2 | atomics (zjit, then zrust) | 97.3% |
| 3 | registers live into landing pads (zjit) | 98.3% |
| 4 | saturating arithmetic, `raw_eq`, `arith_offset`, `bswap`, `ptr_mask`, 128-bit integers (zrust only) | 99.1% |
| 5 | `llvm.aarch64.isb` (zjit, then zrust) | 99.4% |
| 6 | C-variadic calls, narrow stack arguments on Apple's AArch64, `#[used(linker)]` (zjit, then zrust) | 99.6% |
| 7 | SIMD values and intrinsics (zjit, then zrust) | 100.0% |
