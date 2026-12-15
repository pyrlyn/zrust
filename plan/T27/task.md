---
status: in progress
priority: P1
complexity: 3
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T27. Native code generation: one proven slice of what zjit refuses

GitHub issue pyrlyn/zrust#55. Confirm from fresh builds which units still go to LLVM and why, then take on the
gaps one at a time, each with a fixture, a differential run and same-host numbers, without overlapping the native
backend work of pull request #52 (vector ABI, NEON, Apple stack packing, `bswap`, wide pairs, `ptr_mask`,
`llvm.aarch64.isb`, C-variadic calls, statics the linker must keep).

Done for this slice when zjit compiles `bitreverse` of every width up to 64 bits, a strict run-pass fixture checks
it against stock rustc, the generated-program differential run shows the fallback gone and no mismatch, and the
compile, run-time, RSS and size numbers before and after are written down.

## Execution plan

1. Tokio's test build (`cargo test -p tokio --features full --lib --tests --no-run`, tokio `0dfdc6ac`) with
   `ZRUST_ZJIT_VERBOSE=2` on `main`, counted by `scripts/zjit_coverage.py`: what stays on LLVM.
2. Compare every reason with the diff of #52; pick a gap #52 does not touch. Generated programs (seed 3, 400
   programs) put `bitreverse` at 49 units; #52 has no change for it.
3. `bitReverse` in `src/codegen/zjit/body.zig` from shifts and masks; 128-bit stays a refusal.
4. `tests/run-pass/bit_reverse.rs` (`zjit: strict`), expected output from an independent reference (string reversal
   of the binary digits in Python).
5. Before and after on one host: difftest seed 3 (`zjit-O0`, `auto-O0`, `llvm-O0`), compile wall, CPU, peak RSS and
   size of the fixture (15 interleaved runs), run time of a loop over `reverse_bits`, Tokio's build.
6. `mise run ci`; pull request.
