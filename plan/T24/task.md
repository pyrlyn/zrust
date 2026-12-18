---
status: in progress
priority: P1
complexity: 5
readiness: 20%
agent: Claude Code / claude-fable-5-2
---

# T24. Tokio target directory at or below 200 MB without sacrificing debugging or incremental builds

The owner requested a 200 MB target directory with debugging and incremental compilation retained. T22 already made the inexpensive changes. This is a measured research and implementation programme, not a promise that the target is feasible on every filesystem or platform.

## Baseline and acceptance

Use the pinned toolchain, Tokio revision and test selection from [T22 measurements](../../docs/perf/2026-12-small-target.md).
With nightly Cargo, legacy mangling, dynamic std and a Tokio dylib, the reported clean target is 531 MB:
210.9 MB executables, 200.2 MB objects with debug information, 50.8 MB rmeta, 35.1 MB rlib, 33.1 MB dylibs.
Rebuilds add about 287.8 MB incremental data; reported total is 820 MB. These are historical logical bytes,
not fresh measurements. Record both unique logical bytes and allocated blocks (including caches and sidecars);
APFS clones can share physical blocks, so acknowledge accounting uncertainty and do not count moving data as savings.

- Goal: <=200,000,000 bytes after clean build and repeated edits/reverts, including necessary retained artifacts.
  Report logical and allocated results independently; compression that only lowers allocation is a separate outcome.
- Preserve the current debug information, panic backtraces, function/source breakpoints and stepping.
  Do not introduce strip, lower debuginfo, or remove live objects. As documented in `docs/ZJIT.md`, the current
  backend emits line tables, not variable/type descriptions or separate frames for MIR-inlined code. Verify these
  additional capabilities when implemented; do not claim they are supported by this baseline.
- Preserve incremental reuse and correctness; report clean, one-crate, one-test, all-target and edit/revert wall/CPU
  times and peak RSS. Compare at least three alternating runs, record environmental load and exact flags.
- Run the same Tokio test selection and compare pass/skip counts; run compiler tests and smoke checks.
  Test debugger/backtrace after rebuild, and after cache restore. Report tradeoffs; no silent regression.
- Use separate bounded scratch targets, no changes to existing Cargo caches or user data, no new dependencies without approval.

## Execution plan

1. **Inventory and bounds.** Extend the read-only target-size analyser to report exact duplicate payloads,
   chunk-level deduplication estimates and per-kind compressibility, hardlink-aware. Compare compression alone,
   dedup alone and combined, including bookkeeping overhead and the incremental directory. Inspect Mach-O
   sections and link-edit tables to identify why test binaries repeat bytes. No changes to artifacts.
2. **Lossless debug storage.** Compare current object files and debug maps with supported DWARF compression or
   debugger-readable split debug formats. On Mach-O verify the actual linker/LLDB support before choosing an
   approach; do not assume ELF compressed-DWARF flags work. Try on a small scratch fixture first. If a compressed
   external store requires restoration, count that store plus simultaneously materialized files, validate checksums,
   and test atomic publication, interrupted builds and independent debugger sessions. Reject any option that makes
   normal debugger use unreliable. Evaluate separate platform-specific ELF support later.
3. **Shared executable code.** Attribute duplicate functions/sections across test executables; distinguish
   identical bytes from relocatable code and symbol identity. Measure safe existing compiler/linker options and
   sharing common test library code first, without changing program semantics or Cargo test discovery. Explore a
   shared test harness only as an opt-in experiment; preserve isolation, test names, selection, panic behavior,
   ABI, TLS, constructors and debugging. Do not conflate identical code folding within a binary with sharing
   across binaries. Compare the 194-executable workload, not just one small test.
4. **Incremental storage.** Measure dependency graph, query cache, work products and duplicated objects after
   every edit/revert. Compare content-addressed immutable storage and lossless compression, keeping rustc's
   required file layout and mmap/seek behavior. Explicitly test cache invalidation on toolchain/flags/target
   changes, concurrent builds, crash recovery and corrupted entries. Never hardlink mutable files or delete
   an artifact still referenced by another compilation, debugger, or process. Count all retained cache bytes.
5. **Metadata and remaining artifacts.** Inspect rmeta/rlib/dylib overlap and serialization/metadata compression;
   preserve compatibility with rustc and linker and use upstream format support where available.
6. **Integrate only verified wins.** Keep measured changes for this pass in #51 with fixtures, rollback
   and platform limits. Re-measure the combined candidate against the same baseline, including peak storage during builds.
   If 200 MB remains unreachable under the constraints, report the measured lower bound and remaining blockers.

The first commits add the measurement foundation. Runtime/storage changes must follow evidence.

Initial measured results: [T24 storage experiments](../../docs/perf/2026-12-t24-storage.md).

## Review plan for #51

Test missing or unreadable inputs to the storage estimator. Measure unique logical bytes and
allocated blocks on cold, unchanged, edited and reverted builds. Run Tokio and step through a
source breakpoint after rebuilding.

## Implementation pass on ec31b88

1. Rebuild the pinned dylib workload in strict debug with Cargo incremental enabled. Count unique
   logical bytes, allocated blocks, peak storage and timings for cold, no-op, edit and revert.
2. Measure alternative representations for the repeated executable/object payload and the incremental
   data. Prefer the existing linker, the system codecs and transparent reuse of intact work products.
3. Implement the measured candidate behind an opt-in switch. Test failures, reproducibility, the full
   executable selection, debugger, backtraces and actual reuse on a second edit. Keep cold and warm
   measurements separate and report peak storage as well as retained size.

The [implementation measurements](../../docs/perf/2026-12-t24-live.md)
cover a shared libtest and offline packing of completed ZRust sessions.
The first shared run measured 376.29 MB cold, 665.89 MB after revert and
529.52 MB packed. The live objects and executables alone take 269.16 MB.

## What landed and what did not

- In `main`: the shared libtest for strict dev tests (#93), the storage estimator (#73), exact logical and
  allocated bytes in its `kinds` report, and the measurements.
- Not in `main`: the session packing of #51. Compressing and restoring rustc's graphs and query caches belongs to
  Cargo Slim (`plan/T25/task.md`, "Separate project"); ZRust keeps no second store. The prototype and its failure
  tests stay at `e09e65c` as input for that project. It cannot reach the goal by itself: packed and idle, the
  target still held 529.52 MB.

The requested 200 MB remains open. The merged [T54 compact layout](../../docs/perf/t54/results.md)
reduces native test executables and duplicate loose rlib objects, with documented LLDB/backtrace
and test coverage on the pinned workload. Its logical medians were 260.21 MB cold and 549.90 MB
after the first revert. The nine measured dependency graphs alone took 227,227,964 logical bytes;
another 59,770,080 held query caches. Changes to retained objects or executables alone cannot meet
the after-edit budget while that working-session representation is unchanged.

The [live budget report](../../docs/SMALL_TARGET.md#checking-a-live-budget) separates those
session files from the rest of the target and refuses to count packed data as a live pass. The
next experiment needs a smaller live representation at the rustc incremental boundary without
worsening correctness, reuse, or debug behavior. Evaluate physical storage changes in Cargo Slim
and count the materialized state as well as any retained backing store. Keep existing ZRust
release and bench behavior unchanged.
