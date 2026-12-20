---
title: Resident rustc after a rust-analyzer parser edit
tags:
  - zrust
  - research
---

# Resident rustc after a rust-analyzer parser edit

## Fresh exports after distinct edits

Seven distinct edits of rust-analyzer's `frontmatter::is_whitespace` reached the first
scalar from `parser::is_rust_whitespace` in **81.06 ms** at the median, against
**863.98 ms** for stock Rust. The ratio of medians was **10.66×**. All seven
were below 100 ms. This measures a primed session on a single predicate. The
stock time includes the incremental Cargo library build, linking the caller
and starting it. The median library build alone took 557.11 ms.

| Series | Stock first, ms | Resident first, ms | Speedup | Under 100 ms | Prior exports used |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Base at 3cba8f17](mir-resident/distinct-final.jsonl) | 845.54 | 95.17 | 8.88× | 5/7 | 0/7 |
| [Full partitioning, early guard](mir-resident/distinct-early-mono.jsonl) | 916.32 | 96.40 | 9.51× | 5/7 | 0/7 |
| [Full partitioning, scalar guard](mir-resident/distinct-full-mono.jsonl) | 812.86 | 84.04 | 9.67× | 7/7 | 0/7 |
| [Checked placement](mir-resident/distinct-leaf.jsonl) | 863.98 | 81.06 | 10.66× | 7/7 | 0/7 |

The last three runs used one Cargo job and started at one-minute loads of
14.40, 10.39 and 8.63. Each row uses its own paired stock baseline. Host
load varied, so the differences between rows include scheduling effects.
For the final run, the cold times were 6.26 s resident and 6.53 s stock.
Edits ranged from 78.41 to 86.53 ms resident and 832.47 to 905.16 ms stock.

The [guard](../../shim/src/leaf.rs) permits reusing rustc's placement for the
reachable functions only after proving that one scalar leaf changed with no
new item edges. Each edit ran full incremental analysis and exported new MIR.
The backend interval fell from 6.03 ms in the scalar guard experiment to
0.30 ms with checked placement. Median recheck time was 73.35 ms including
44.44 ms of overlapping project validation. Initial checks took 3.21 ms,
final checks and index publication took 2.68 ms and writing MIR took 0.47 ms.
These phase medians are independent.

The [raw run](mir-resident/distinct-leaf.jsonl) covers U+00A0 through U+00A6.
Every edit used the same compiler PID, loaded its initial graph and recorded
`checked_leaf=1`, `export_reused=0`, `export_ns>0`, `graph_confirmed=1` and
`cargo_runs=0`. All seven table hashes were distinct. The harness also
rejects a MIR hit on an edit. See [reproduction](#reproduction) for the commands.

## Edit latency at 3cba8f17

The [resident runner](../MIR_RUN.md#resident-incremental-analysis) keeps the first incremental graph and discards the working directory after each repeat. Every edit runs full rustc analysis. Exact undo and redo can reuse one previously verified export after checking fresh dep-info. The distinct series forces fresh metadata and backend export every time.

Both median targets were met in the original alternating scenario. Distinct edits met the latency target. Their speedup was **8.88×**, short of 10×. With the measured stock baseline those edits would need to reach 84.55 ms at the median, a reduction of 10.61 ms. These observations concern the real `parser::is_rust_whitespace` predicate. The measurements cover only the parser and its caller.

| Final series | Stock first result, ms (range) | Resident first result, ms (range) | Ratio | Under 100 ms | Reused exports |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Add U+00A0 and restore](mir-resident/alternating-final.jsonl) | 837.41 (818.80–862.84) | 81.72 (77.90–100.14) | 10.25× | 6/7 | 6/7 |
| [Distinct U+00A0 through U+00A6](mir-resident/distinct-final.jsonl) | 845.54 (824.83–876.96) | 95.17 (90.84–114.69) | 8.88× | 5/7 | 0/7 |

| Median phase, ms | Initial checks | Recheck | Project check within recheck | Final checks and index | MIR write | Stock Cargo library alone |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Alternating | 6.28 | 67.13 | 47.76 | 6.97 | 0.45 | 501.41 |
| Distinct | 5.04 | 81.94 | 40.84 | 6.49 | 0.36 | 499.82 |

Each column uses its own median. The end-to-end ratio divides the two first-result medians and includes building and launching the stock caller. Index zero is cold and excluded. For the alternating series, cold first results took 5.74 s resident and 6.33 s stock. For distinct edits the corresponding times were 6.10 s and 6.37 s. Every edit confirmed the overlapping check. Six edits in each series reused the registrations while still recomputing the project fingerprint. The initial addition in the alternating series took 100.14 ms.

## Intermediate measurements

Earlier iterations reinstalled every watch on every edit. Before reserving descriptors for ordinary reads, [alternating edits](mir-resident/edits.jsonl) took 95.84 ms against 989.83 ms stock (10.33×) and [distinct edits](mir-resident/distinct.jsonl) took 115.38 ms against 972.22 ms (8.43×). A second run with the descriptor reserve took [147.71 ms against 1329.61 ms](mir-resident/alternating-capped.jsonl) (9.00×) and [138.06 ms against 1214.18 ms](mir-resident/distinct-capped.jsonl) (8.79×). Both the host load and the stock times varied. These runs do not isolate the cost of changing the descriptor budget. An early exploratory run stopped with `ChangedTools` when the worker was rebuilt and supplied no timing summary.

## Baseline at 6e558f78

On five edits, [resident analysis](../MIR_RUN.md#resident-incremental-analysis) reached the first computed scalar in **163.4 ms** at the median. Incremental stock Rust took **898.9 ms** including Cargo, building the caller and starting it. The ratio of medians was **5.50×**. All five edits missed the 100 ms target. Reaching 10× against this baseline would require at most 89.9 ms.

| Edit | Stock first result (ms) | Resident first result (ms) | Resident recheck (ms) | Final checks and index (ms) |
| --- | ---: | ---: | ---: | ---: |
| Add U+00A0 | 898.9 | 174.4 | 115.6 | 50.9 |
| Restore | 882.6 | 173.2 | 107.8 | 55.5 |
| Add U+00A0 | 893.9 | 163.4 | 105.3 | 51.6 |
| Restore | 930.6 | 154.1 | 101.3 | 45.1 |
| Add U+00A0 | 1020.9 | 152.9 | 105.9 | 41.8 |

The [raw observations](mir-resident/raw.jsonl) include a separate cold request. It took 6.45 s with Cargo and graph priming and 6.57 s for stock Rust. The median standalone stock Cargo library build took 549.4 ms on edits. The end-to-end ratio describes this predicate workload only.

The initial checks took 6.9 ms at the median. The recheck interval took 105.9 ms, including 36.3 ms of concurrent project validation. The runner checked inputs again and updated the index in 50.9 ms, plus 0.7 ms for the MIR write. These are independent medians. Even the shortest recheck exceeded 100 ms. The pinned rustc driver creates a new compiler context per invocation. It reloads query data but still expands macros, resolves names, emits metadata and finalizes incremental state.

## Reproduction

Use a clean rust-analyzer checkout at `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` with dependencies available offline. The run used an Apple M3 Max on macOS 27.0.1 with the pinned nightly. The one-minute load averages at the start of the alternating and distinct runs were 10.23 and 10.50. At baseline the value was 17.5. There was no idle filter.

```sh
mise install
export CARGO_BUILD_JOBS=1 MISE_JOBS=1
mise run bench-mir-resident -- --source "$RA" --rounds 7
mise run bench-mir-resident -- --source "$RA" --rounds 7 --distinct
mise run test-mir-resident -- --source "$RA"
```

The [harness](../../scripts/bench_mir_resident.py) edits a private Git archive. It alternates measurement order on the same source with separate Cargo targets. Stock Rust uses `CARGO_INCREMENTAL=1`, Cargo's dev profile, the [parser build and caller](../../scripts/bench_mir_parser.py) and the stock [oracle](../../tests/mir/whitespace.rs). The parent starts timing after writing the source, immediately before sending LF or invoking Cargo, and stops on the first scalar event on stderr. The time excludes printing the complete table.

Every edit loaded the incremental graph in the same PID, skipped Cargo and returned from ZJIT on entry 33. All 1,112,064 scalar answers matched stock Rust for each sweep. The harness also checks the expected scalar change independently against the original table. An unchanged request reused MIR. The harness triggered a type error (E0308) and a borrow error (E0506). Both requests stopped without execution events, table output or changes to the cached MIR and index. Between the failures a fresh session reproduced the last good table.

The [race check](../../scripts/check_mir_resident.py) pauses its own compiler during an undo and again during a previously unseen edit. It adds and removes a module while the runner is waiting. It requires rejection even though the directory listing has been restored. Two further sessions change only the parser leaf. One adds an invalid integer pattern and the other introduces an environment read. The runner must reject both without output or cache updates. A separate session limits open descriptors to 256, checks that full verification accepts a valid edit, then changes the workspace manifest and requires rejection with intact cache entries.
