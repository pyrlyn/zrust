---
title: Resident rustc after a rust-analyzer parser edit
tags:
  - zrust
  - research
---

# Resident rustc after a rust-analyzer parser edit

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

Use a clean rust-analyzer checkout at `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` with dependencies available offline. The run used an Apple M3 Max on macOS 27.0.1 with the pinned nightly. The starting one-minute load average was 17.5. There was no idle filter.

```sh
mise install
CARGO_BUILD_JOBS=1 MISE_JOBS=1 mise run bench-mir-resident -- --source "$RA" --rounds 5
```

The [harness](../../scripts/bench_mir_resident.py) edits a private Git archive. It alternates measurement order on the same source with separate Cargo targets. Stock Rust uses `CARGO_INCREMENTAL=1`, Cargo's dev profile, the [parser build and caller](../../scripts/bench_mir_parser.py) and the stock [oracle](../../tests/mir/whitespace.rs). The parent starts timing after writing the source, immediately before sending LF or invoking Cargo, and stops on the first scalar event on stderr. The time excludes printing the complete table.

Every edit loaded the incremental graph in the same PID, skipped Cargo and returned from ZJIT on entry 33. All 1,112,064 scalar answers matched stock Rust for each sweep. Only U+00A0 changed. An unchanged request reused MIR. The harness triggered a type error (E0308) and a borrow error (E0506). Both requests stopped without execution events, table output or changes to the cached MIR and index. Between the failures a fresh session reproduced the last good table.
