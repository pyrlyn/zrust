# T32. zjit: lower `#[inline(always)]` callees in place

Merged in [#64](https://github.com/pyrlyn/zrust/pull/64) (`e3814fb`). `inlinable` and `lowerInlined` in `src/codegen/zjit/body.zig`; test:
`tests/run-pass/inline_always.rs` (`zjit: strict`, debug info on).

The differential runs of seeds 2 and 3 have no mismatch. The numbers of the twelve programs before and after are in
the [report](../../docs/perf/2026-12-t32-inline-always.md).
