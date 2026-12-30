# T27. Native code generation: `bitreverse`

Merged in [#59](https://github.com/pyrlyn/zrust/pull/59) (`c9a8c30`). zjit compiles `bitreverse` of every width up to 64 bits; 128 bits stay a refusal.
`tests/run-pass/bit_reverse.rs` (`zjit: strict`) checks it against stock rustc.

The differential run of seed 3 went from 49 fallbacks to one, a 128-bit one, with no mismatch. The
[numbers](../../docs/perf/2026-12-t27-bitreverse.md) before and after include a cost: a loop over `reverse_bits` runs
29% slower than when that unit went to LLVM.
