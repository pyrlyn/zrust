# T71. Resident incremental rustc for a library body edit

Local implementation and measurements in `3c838e9f82a2687af5bb1c61aaa62c4236652a21`
on `3cba8f17e0fa93a3d6ef2b87bf0675bc62f29784`.

The [resident compiler](../../docs/MIR_RUN.md#resident-incremental-analysis)
runs full incremental analysis on each edit. For one verified scalar leaf it
resolves the original placement in the new compiler context and exports fresh
MIR without repartitioning the crate. Other changes require the regular
collection and metadata queries. The runner checks independent inputs
concurrently and joins the checks before polling for filesystem changes.

The shared packages do not expose rustc's private HIR and item queries or
the checked MIR session protocol. This change reuses the pinned compiler,
existing encoder, graph and cache guards, and Zig standard library. It adds
no dependencies.

The [paired run](../../docs/perf/mir-resident.md#fresh-exports-after-distinct-edits)
measured 81.06 ms to the first result against 863.98 ms for stock Rust
including the caller, a 10.66× ratio of medians. All seven distinct edits
finished under 100 ms and matched stock on every Unicode scalar. Each used
the same worker, loaded the graph, skipped Cargo and produced a new export.
The result is specific to this primed rust-analyzer predicate workload.

- All 73 MIR runner tests passed. The MIR unit, debug backend, Cargo JIT
  and JIT linker checks passed all 35 build steps.
- The shim passed 18 tests. Its separate installation cost benchmark
  requires `ZR_BENCH_DIR` and was ignored by the ordinary test harness.
- The rust-analyzer checks rejected type and borrow errors, a new environment
  read, transient modules during an undo and a fresh export, and a changed
  manifest. Rejected requests produced no execution or cache changes.
  Full verification succeeded under the 256-descriptor cap.
- Documentation tests, formatting checks for the new Rust module, worker
  and changed Zig files, and Git whitespace checks passed.
