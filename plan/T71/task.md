---
status: in progress
priority: P1
complexity: 5
readiness: 85%
agent: OpenAI / GPT-6
---

# T71. Resident incremental rustc for a library body edit

Keep one isolated compiler alive across edits of a checked library. Reuse rustc's
incremental analysis while preserving the Cargo, dep-info and MIR checks of T67.

1. Add a thin rustc_driver entry point in shim and a serial session in src/mir.
2. Pin the command and inputs, verify each response before publication and drop
   the session on errors. Cover failures and clean shutdown in runner tests.
3. Compare the time to first result on rust-analyzer's parser against stock
   Rust for the same edit and verify all scalar answers and rejection paths.
   The performance targets are under 100 ms and at least 10x faster.

## Current result

The [session](../../docs/MIR_RUN.md#resident-incremental-analysis) runs the
real parser with a fixed rustc PID and a required incremental graph. The
[paired edit run](../../docs/perf/mir-resident.md) verified the outputs and
rejection paths. Both speed targets remain open. Median time to first result
was 163.4 ms against 898.9 ms for incremental stock Rust. The 105.9 ms
recheck alone exceeds the full budget. The next performance work needs to
reduce rustc's per-request work and the 50.9 ms final verification interval
without weakening the checks.
