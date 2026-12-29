# T30. zjit: branch on comparisons, and checked arithmetic in registers

Merged in [#62](https://github.com/pyrlyn/zrust/pull/62) (`7ba8ccd`). `fusible`, `checkedOp` and `halfOf` in `src/codegen/zjit/body.zig`; test:
`tests/run-pass/fused_branches.rs` (`zjit: strict`).

A counting loop went from 0.81 to 0.38 s ([report](../../docs/perf/2026-12-t30-fused-branches.md)). The differential
runs of seeds 2 and 3 have no mismatch.
