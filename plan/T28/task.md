---
status: in progress
priority: P2
complexity: 4
readiness: 40%
agent: Anthropic / claude-opus-5-5
---

# T28. Optimization across codegen units and crates

GitHub issue pyrlyn/zrust#53. Audit how a crate becomes objects (partitioning, lowering, linkage and visibility,
object ownership, the optimizer pipeline), find where stock rustc optimizes across units and crates and zrust does
not, and add an opt-in only for cases shown safe and shown to pay, with differential tests against stock rustc.

Done when the opt-in exists for a measured gain, multi-crate differential tests cover inlining, generics, globals,
exports, panics, incremental edit and revert and mixed native/fallback linking, and the numbers (cold, warm and
edit builds, run time, size, peak RSS, debug and incremental evidence) are written down.

## Execution plan

1. Audit into `docs/CROSS_CGU.md`.
2. Two-crate program through stock rustc and zrust with `-C lto` unset, `off`, `thin`, `fat`, linker-plugin LTO:
   found that `thin` and `fat` fail to link under zrust; refuse them clearly in the shim (`upstream_lto`), test in
   `build.zig`.
3. `tests/multi-crate` in `build.zig`: stock, zjit alone, `-O`, `-O` with one unit, zjit library with LLVM
   program, LLVM library with zjit program.
4. Measure a crate whose hot calls cross modules: stock `-O` (crate-local ThinLTO), zrust `-O`, both with one unit.
5. Open as a draft. Left: a workload where calls across units survive MIR inlining (then a module merge in
   `zrust-codegen`, opt-in, incremental off), multi-crate incremental edit and revert, debug-info comparison,
   Tokio with `codegen-units = 1`.
