---
status: in progress
priority: P1
complexity: 5
readiness: 95%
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

## Baseline at 3cba8f17

The [session](../../docs/MIR_RUN.md#resident-incremental-analysis) runs the
real parser with a fixed rustc PID and a required incremental graph. The
[paired measurements](../../docs/perf/mir-resident.md) reached 81.72 ms
against 837.41 ms for stock Rust (10.25×) with alternating add and restore
edits. Six of seven edits could reuse a previous export after full analysis.

Seven distinct edits needed fresh exports and measured 95.17 ms against
845.54 ms (8.88×). Five finished below 100 ms. Reaching 10× for distinct
edits was still open at that point. At this baseline the remaining gap is 10.61 ms.
The median recheck alone took 81.94 ms.

## Changes from 6e558f78

- Keep the primed graph immutable. Run full analysis and check fresh dep-info
  even on an exact undo. Discard per-edit incremental outputs after use.
- Retain complete vnode registrations for overlapping project checks. Check
  paths, metadata, negative lookups and events before publication. Repeat
  the full walk when coverage is incomplete.
- Exercise graph loss, atomic saves, late diagnostics, an in-flight module
  change and constrained file descriptors. Compare every answer to stock
  Rust for both repeated and distinct edits.

## Follow-up from 3cba8f17

1. Inspect the pinned driver's full analysis and late queries. Reduce work
   for fresh exports only where the compiler can prove the change is local.
2. Reuse the existing shim encoder, input checks and session protocol.
   Test invalidation, diagnostics and complete fallback on other changes.
3. Require fresh MIR on every distinct edit, compare against stock Rust
   and record the paired measurements and fail-closed results.
