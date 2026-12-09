---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Cursor / grok-4.7
---

# T35. Compile the SIMD arithmetic zjit still handed to LLVM

T33 and T34 build integer SIMD from scalar lanes, including lane counts that are not powers of two.
Float arithmetic and comparisons, integer saturating arithmetic, and reductions were still refused,
so a unit that used them went to LLVM. This builds those operations from the scalar operators zjit
already has. Fallback stays for anything this does not implement.

Done means: `tests/run-pass/simd_lanes.rs` and `tests/run-pass/simd_float.rs` pass under strict zjit,
under LLVM, with `-O`, and under the pinned stock rustc. A funnel shift is still refused, and the
provider fixtures count that float program as native rather than as a fallback.

Check: `ZRUST_BACKEND=zjit` on both programs, the same programs under stock rustc, LLVM and `-O`,
`tests/support/darwin-vector-ops.sh` on Apple ARM64, and `scripts/bench_backend_audit.py`.
The audit for this checkout is in `docs/perf/2026-12-t35-simd-float.md`.
