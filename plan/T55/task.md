---
status: in progress
priority: P0
complexity: 5
readiness: 20%
agent: Claude Code / claude-fable-5-2
---

# T55. Make a cold debug start take a few seconds at any project size

T47 and T52 brought a cold start of rust-analyzer with one edited package to about 3 s. The rest still grows with the
project: an edit in a crate others depend on compiles all of them again, one changed dependency loses the whole
prepared set, and placing units, Cargo's freshness check and the link at launch visit everything
([analysis and measurements](../../docs/perf/t55/analysis.md)).

Done means: in an empty target and a clean checkout, with stored results of unchanged crates, the time from the start
of the build to the program's first checked answer depends on what changed and not on the size of the project. A start
with nothing stored anywhere cannot have that property. It is reported beside the others and never as one of them.

| Scenario, strict debug through ZJIT on Apple Silicon | Now | Goal |
| --- | ---: | ---: |
| Generated workspace of 800 crates, program edited, stored results | 1.44 s build | at most 0.3 s above the same with 50 crates |
| The same 800 crates, private body edit in the bottom crate | 10.83 s in place | at most 1.5 s, in place and from the store |
| Chain of 200 crates, the same edit | 16.70 s in place | at most 1.5 s, in place and from the store |
| rust-analyzer, body edit in `hir-ty`, stored results | 9.85 s, p95 11.63 s | under 3 s at the p95 |
| rust-analyzer, one third-party dependency changed | 23.74 s, a missed set: everything compiles | only that crate and what reads its change |
| rust-analyzer, nothing stored | 20 to 24 s | reported, no regression |

## Prompt for the implementing agent

You are working on ZRust, a Rust compiler whose debug builds use rustc's frontend, a thin Rust shim and the ZJIT code
generator. Make cold debug starts independent of project size, as defined above.

**Read first:** `AGENTS.md`, `docs/perf/t55/analysis.md`, `docs/perf/t47/results.md`, `docs/CARGO_SETS.md`,
`docs/FRONTEND_CACHE.md`, "Strict Cargo builds" in `docs/ZJIT.md`, and T52 (pull request 110: `docs/perf/t52/results.md`,
`shim/src/early_metadata.rs`). Then `src/cargo.zig`, `src/cargo_set.zig`, `src/frontend_cache.zig`, `src/main.zig`,
`src/jit_main.zig`, `src/jit/link.zig`, `shim/src/backend.rs` and `scripts/bench_cold.py`.

**Rules:**

- T52 belongs to another session. Do not touch its branch or worktree. Start from `main` once it is merged. If it is
  not, ask the owner before changing `early_metadata.rs` or `cargo_set.zig`.
- Claim this task, use your own worktree, and make one pull request per stage. Merge nothing yourself.
- Driver and runner code is Zig. Rust only in `shim/`. No new dependency and no patched rustc without the owner's
  approval.
- Strict debug stays on ZJIT alone, with zero in every LLVM counter. Release and bench do not change.
- A wrong hit is worse than a slow build. Every doubt is a miss with a named reason, and a broken store never fails
  a build.
- Keep a change only if alternating A/B rows show the gain. Write down what was dropped and why.

**Stages, in this order.** Stop after a stage whose result contradicts the analysis, and report before going on.

1. **Measure growth.** Add a generated workspace to the benchmarks (wide and deep, 50, 200 and 800 crates, as the
   analysis describes) and the missing rust-analyzer rows: edits in `hir-ty`, one that keeps line numbers and one that
   adds a line, and one changed third-party dependency. Report time, compiler processes, real rustc runs and bytes.
2. **Leave dependents alone when what they read is the same.**
   - Give each library an interface digest: its metadata without the source file's checksum and without the crate
     hash, plus T52's list of compiled generic functions. Unchanged digest, unchanged crate hash.
   - Find where the hash can be set before Cargo is told that the metadata is ready. The prototype patched a finished
     rlib, which is too late for a pipelined build. The `.rmeta`, the rlib and the incremental session must agree.
   - `zrust-rustc` then answers for a dependent whose sources, flags, environment and dependency digests are unchanged
     by restoring its outputs and replaying its messages, without starting rustc.
   - Start with edits that keep every position. Then handle added lines: separate the positions that end up in code
     (line tables, `Location::caller`, generic and inlined bodies) from those only messages use. If that needs a
     patched rustc, stop and bring the owner the numbers.
   - Measure what an answered unit costs. If a chain of 200 misses the goal because of Cargo's own processes, that
     decides stage 4.
3. **Store crates, not sets.** Build steps 2 and 3 of `docs/FRONTEND_CACHE.md` on the code `cargo_set.zig` already
   has. Every successful build fills the store. A changed dependency misses only itself and what reads its change.
   Third-party crates hit across workspaces. For workspace crates in another path, remap paths only if breakpoints,
   panic messages and `env!` stay right; otherwise the path stays in the key. Keep the checks for what Cargo cannot
   see: SDK, C compiler and environment of build scripts. Add a size limit and cleanup.
4. **Do not visit what did not change.** Hash files when they enter the store, keep them read-only, and place an
   unchanged graph as one snapshot. Before trusting a file without a new hash, compare size, time and inode with the
   record. Any difference means a full check. Then let ZRust decide from one digest of the graph that nothing below the
   changed crates needs Cargo. Cargo stays the authority whenever that digest misses.
5. **Link once.** Store the linked form of unchanged crates and have the runner map it and bind only what changed.
   Initializers, thread locals, unwinding and the debugger have to work as before.
6. **Only then, builds with nothing stored.** Prototype the analysis on demand that T52 describes and measure it on
   the whole chain. Keep it only with a clear gain and the same errors as before. Do not promise a goal for this case.

**Tests that must exist before a stage is called done:**

- The program shows the new behaviour after each kind of edit: private body, generic body, `#[inline]` body, constant,
  static, trait impl, macro, signature, `build.rs` input, and an added line above a function that panics.
- Each of these that reaches a dependent compiles it again. A test fails when the digest leaves out the generic list
  or any part of the metadata except the two named above.
- Misses after a changed lockfile, feature, flag, SDK, C compiler, toolchain and ZRust. A damaged file, an LLVM object
  in the store, two builds at once and an interrupted one.
- An incremental session continues correctly after a restored build, and warnings appear as before.
- LLDB stops at the right line in a restored crate, and backtraces are right after lines moved below it.

**Report:** raw rows in `docs/perf/t55/`, at least ten alternating rounds per scenario with median and p95, and for
each stage what was kept, what was dropped and what still grows with size. Open with the answer to one question: how
long does an 800-crate project take compared with a 50-crate one?

Decisions for the owner, with the default until answered:

- May a cold start use stored results of unchanged crates? Default: yes, the goal is impossible without it.
- May the store be shared between machines, for example filled by CI? Default: no, local only. A machine's first build
  then stays slow.
- May ZRust skip Cargo when nothing below the edit changed? Default: prototype in stage 4, and ask before merging.

Check: the growth benchmark of stage 1 meets the table, `zig build test` passes, and every native row audits zero LLVM
work.

## Execution plan

One pull request for each stage, in the order above. A stage starts when the one before it is merged or the owner says
so. This is the first.

1. `scripts/bench_growth.py` (`mise run bench-growth`): the workspaces of the analysis, wide and deep. Each round
   builds from sources, edits in place and edits in an empty target with the prepared set. The bottom crate is edited
   once at the same length and once with a line more. Every row checks the number the program prints, which changes when
   any dependent keeps an old copy, and that nothing went to LLVM.
2. `scripts/bench_cold.py`: scenarios `hir-ty`, `hir-ty-line` and `dependency` for rust-analyzer, all from the set of
   the unedited checkout.
3. Unit tests for both without a compiler (`mise run test-bench-cargo`), and `docs/perf/growth.md`.
4. Ten alternating rounds, raw rows and a report in `docs/perf/t55/`. Compare with the analysis, and stop if they
   contradict it.

### Stage 2

1. `shim/src/interface_hash.rs`: the crate hash covers the metadata without the checksums of the source files. It is
   set at rustc's message that the metadata is written, which comes before Cargo can read it and before rustc reads the
   file back for the library. No patched rustc is needed. A strict debug crate no longer carries the checksum of a file
   of another crate in its debug information, as it would go stale.
2. `zrust-rustc` keeps a library's outputs and messages beside what they were made from: arguments, tracked
   environment, contents of its sources, and for each crate below the crate hash and the list of generic functions. It
   answers with them when all are the same. A crate below that is a proc macro counts by the contents of its library.
3. Tests: each kind of edit of the task's list, with a digest that leaves something out made to fail.
4. Measure what an answered unit costs, on the chain of 200 above all.
5. Edits that add a line still change the hash, as positions are in the metadata. Find out how much of that is only for
   messages. If it needs a patched rustc, stop and bring the numbers.
