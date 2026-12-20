---
title: Checked MIR reuse on rust-analyzer
tags:
  - zrust
  - research
---

# Checked MIR reuse on rust-analyzer

All 45 verified hits skipped root analysis. On the prepared parser with ZJIT, median time to the first answer fell from 472.3 ms to 369.6 ms. Reuse was faster in seven of nine rounds. For the small caller into the native parser the median rose from 450.5 ms to 632.2 ms. The cost of checking the inputs and running Cargo matters most when the root itself is cheap to compile.

The prepared stdx medians were close, and only four of nine paired runs favored reuse. On the stdx edit itself, a fresh analysis without cache publication was faster in all nine rounds. The following launch hit the updated entry and finished its first call earlier in all nine. The machine was busy throughout the experiment. See the [CPU observations](#conditions-and-reproduction) before interpreting small differences.

These are local measurements of three Unicode sweeps. They do not measure language server startup. The [runner guide](../MIR_RUN.md#reusing-checked-mir) describes the opt-in mode and its trust assumptions.

## What ran

The [harness](../../scripts/bench_mir_cache.py) uses rust-analyzer [ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). For each launch it compares the complete result table for 1,112,064 Unicode scalars with the corresponding [stock Rust oracle](../../tests/mir/whitespace.rs). A zero exit alone cannot pass the check.

| Case | Fresh analysis | MIR cache | Observable result |
| --- | --- | --- | --- |
| [stdx](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) | T64 with a core adapter | Same adapter policy plus checked MIR | The unmodified function returns true for 4,766 scalars. Adding U+00A0 in the root changes that count to 4,767. The adapter still hits. |
| [Parser caller](../../tests/mir/keep.rs) | T64 with a parser adapter | Same adapter policy plus checked MIR | A small test caller negates the real Cargo-built parser result. Adding U+00A0 in [the dependency](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295) reduces the count from 1,112,053 to 1,112,052. Both caches miss. |
| [Parser with ZJIT](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) | Fresh MIR and local promotion | Reusable MIR and local promotion | The original public function returns true for 11 scalars. Each process promotes the local leaf after 32 entries. The first native return is at entry 33 and 1,112,032 native calls complete. |

The two adapter cases use `--no-jit`. The direct parser case has no native adapter. The [native checks](../../scripts/bench_mir_native.py) require 1,112,064 parser calls from the test caller, or 1,112,064 lowercase and 1,109,324 uppercase calls from stdx. Every edit is confined to a private checkout. The [edit harness](../../scripts/bench_mir_adapter.py) checks that the stock result differs by exactly the byte for U+00A0 before accepting either runner.

## Evidence for reuse

All 270 launches matched stock byte for byte. The 90 launches with the MIR cache enabled produced 45 new entries and 45 hits. All 45 hits reported zero MIR export time and lacked a Cargo root frontend section. All 45 misses had that section. The 72 native-import launches in each of the two runner modes had 45 adapter hits and 27 adapter builds. No MIR launch produced a root archive.

The [raw rows](mir-cache/raw.csv) retain the answer digest, counters, timing intervals, cache sizes and CPU observations. The baseline digests agree with the [T62 parser](mir-parser/raw.csv) and [T64 native runs](mir-adapter/raw.csv). The [local suite](../../scripts/test_mir.py) separately observes invocations of the root rustc command, including after same-size edits with restored modification times. It checks environment changes, conflicting module paths, compiler replacement, changed imports, transitive edits, an invalid borrow, unsupported MIR, an untracked procedural macro, corruption, swapped entries, concurrent writers and a build script overriding the requested root.

## Time to first answer

The [parent process](../../scripts/bench_mir_parser.py) starts the clock before invoking the build command and stops it when the first completed answer for U+0000 appears on stderr. Cells show median [minimum, maximum] in milliseconds across nine rounds. Stock includes building and linking a small oracle on each launch. The prepared stage table below also shows its execution time alone.

| Case | State | Stock Rust | Fresh analysis | MIR cache |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 2,343.0 [1,804.1, 2,953.6] | 2,040.7 [1,503.6, 2,981.7] | 2,134.1 [1,561.4, 7,338.5] |
| stdx | Prepared | 1,124.8 [807.4, 1,439.6] | 540.4 [439.7, 701.6] | 532.1 [433.7, 1,642.3] |
| stdx | Edit | 1,127.7 [912.7, 1,580.8] | 536.3 [489.5, 997.4] | 761.3 [673.7, 1,203.4] |
| stdx | After edit | 1,095.9 [939.3, 1,750.1] | 604.4 [452.5, 1,000.9] | 484.8 [423.9, 634.9] |
| Parser caller | Cold | 2,534.1 [1,826.3, 4,651.5] | 2,873.5 [2,083.8, 4,092.2] | 2,537.7 [2,114.1, 7,765.2] |
| Parser caller | Prepared | 713.1 [601.5, 1,217.9] | 450.5 [379.9, 2,907.9] | 632.2 [505.1, 2,069.8] |
| Parser caller | Edit | 993.2 [889.9, 2,975.6] | 1,000.1 [823.5, 2,101.2] | 1,138.5 [1,050.7, 3,331.3] |
| Parser caller | After edit | 663.7 [594.5, 851.1] | 392.4 [342.0, 1,029.5] | 560.1 [488.9, 929.8] |
| Parser with ZJIT | Cold | 2,552.7 [2,076.7, 3,170.4] | 2,075.5 [1,763.6, 3,551.3] | 2,227.9 [1,600.3, 3,056.6] |
| Parser with ZJIT | Prepared | 963.3 [919.6, 1,179.2] | 472.3 [371.3, 745.2] | 369.6 [348.5, 829.0] |

### Within each round

The paired saving is the fresh analysis time minus the cache-enabled time in the same round. A negative value means the cache-enabled command took longer. Both modes start cold with empty targets and caches. The cold row therefore measures setup costs and variability.

| Case | State | Earlier with reuse | Paired saving in ms |
| --- | --- | ---: | ---: |
| stdx | Cold | 3/9 | -210.7 [-4,356.8, 380.1] |
| stdx | Prepared | 4/9 | -2.6 [-940.6, 94.6] |
| stdx | Edit | 0/9 | -206.0 [-415.3, -149.6] |
| stdx | After edit | 9/9 | 114.7 [10.9, 366.1] |
| Parser caller | Cold | 6/9 | 20.2 [-4,711.0, 528.6] |
| Parser caller | Prepared | 2/9 | -128.6 [-447.2, 838.1] |
| Parser caller | Edit | 1/9 | -203.8 [-1,230.1, 29.3] |
| Parser caller | After edit | 1/9 | -169.6 [-326.8, 113.7] |
| Parser with ZJIT | Cold | 4/9 | -5.8 [-775.4, 970.4] |
| Parser with ZJIT | Prepared | 7/9 | 67.1 [-89.8, 286.2] |

## Where the time went

The following intervals are from prepared launches. They overlap. In particular, the root command is inside the interval through the envelope. The complete [per-metric summary](mir-cache/summary.csv) includes the cold dependency window and builds after edits.

| Stage | Unit | stdx | Parser caller | Parser with ZJIT |
| --- | --- | ---: | ---: | ---: |
| Run the linked stock oracle | ms | 108.8 [97.7, 146.9] | 99.1 [90.3, 177.1] | 105.1 [92.4, 174.6] |
| Through the envelope, fresh | ms | 394.0 [281.9, 530.9] | 222.9 [204.1, 1,637.2] | 463.3 [366.0, 737.8] |
| Through the envelope, hit | ms | 438.9 [341.8, 1,494.1] | 448.1 [366.8, 1,802.9] | 364.0 [343.4, 821.4] |
| Root command, fresh | ms | 240.0 [190.0, 310.0] | 60.0 [50.0, 370.0] | 280.0 [240.0, 350.0] |
| Root wrapper, hit | ms | 20.0 [20.0, 70.0] | 40.0 [30.0, 80.0] | 20.0 [20.0, 50.0] |
| Installation and MIR lookup | ms | 79.4 [63.7, 384.0] | 93.7 [78.9, 366.3] | 80.7 [72.2, 122.1] |
| Decode and validate, hit | ms | 0.059 [0.051, 0.086] | 0.059 [0.049, 0.297] | 0.056 [0.050, 0.065] |
| Native binding, fresh analysis | ms | 153.2 [136.1, 180.3] | 220.6 [169.3, 1,257.3] | — |
| Native binding, MIR hit | ms | 83.0 [77.7, 117.9] | 145.3 [125.6, 438.5] | — |
| First promotion pause, hit | ms | — | — | 0.088 [0.081, 0.155] |
| After the promotion, hit | ms | — | — | 42.2 [38.4, 53.1] |
| After first result, hit | ms | 67.9 [58.2, 79.7] | 53.7 [47.4, 64.3] | — |
| Runner peak, hit | MiB | 4.9 [4.5, 4.9] | 4.6 [4.6, 4.7] | — |
| Children peak, hit | MiB | 72.9 [72.6, 73.1] | 73.6 [73.4, 73.7] | — |
| MIR entry | bytes | 5,321 | 3,934 | 7,106 |

- The Cargo root unit still runs on a hit. Its duration covers the [wrapper](../../src/mir/checked.zig), including rechecking the inputs and replaying the verified stream. The harness checks Cargo's frontend section against the measured analysis count. A missing phase is blank in the CSV.
- `frontend_done_ns` includes the installation query, Cargo and envelope handling. `export_ns` is nested inside it. The MIR lookup counter includes the shared installation identity and the wrapper's lookup. On misses the post-compile input check is part of the root command. The timestamp precedes graph validation. On misses `decode_ns` also includes `mir_store_ns` for publication.
- In the adapter cases, T64 charges installation identification to binding. With both caches enabled, the same work moves to MIR lookup and is shared. Comparing binding alone would overstate the improvement. Each launch still validates import signatures and the current native artifacts, then binds the library. Child RSS includes Cargo and compiler processes.
- The direct parser case measures synchronous promotion and the time left after promotion. The adapter cases record the remaining sweep and output after the first answer. The linked stock row includes process startup, the sweep, writing the table and exit.

## Complete command

The clock ends at process exit after writing the table. The parent then reads back and compares the bytes. Units are milliseconds.

| Case | State | Stock Rust | Fresh analysis | MIR cache |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 2,366.7 [1,824.2, 2,976.9] | 2,107.9 [1,566.9, 3,064.3] | 2,209.2 [1,620.7, 7,414.1] |
| stdx | Prepared | 1,150.5 [826.6, 1,465.6] | 607.7 [499.0, 774.5] | 603.2 [492.5, 1,719.6] |
| stdx | Edit | 1,149.0 [934.1, 1,608.4] | 604.9 [561.3, 1,095.1] | 832.2 [756.4, 1,301.3] |
| stdx | After edit | 1,119.2 [958.9, 1,775.0] | 674.1 [521.0, 1,088.5] | 557.9 [490.6, 730.1] |
| Parser caller | Cold | 2,551.1 [1,842.5, 4,672.9] | 2,932.6 [2,129.2, 4,160.2] | 2,589.0 [2,163.3, 7,812.1] |
| Parser caller | Prepared | 732.1 [618.9, 1,240.2] | 504.7 [426.2, 3,008.9] | 686.6 [556.5, 2,131.7] |
| Parser caller | Edit | 1,009.6 [909.5, 3,000.5] | 1,052.5 [874.1, 2,168.4] | 1,189.4 [1,100.2, 3,399.0] |
| Parser caller | After edit | 683.9 [612.0, 871.9] | 441.9 [388.8, 1,091.3] | 611.9 [537.4, 979.0] |
| Parser with ZJIT | Cold | 2,568.0 [2,091.1, 3,191.4] | 2,128.5 [1,801.9, 3,613.0] | 2,281.3 [1,639.2, 3,103.9] |
| Parser with ZJIT | Prepared | 979.2 [935.6, 1,200.2] | 518.8 [415.2, 796.6] | 410.4 [387.5, 883.1] |

## Conditions and reproduction

The [measured revision](https://github.com/pyrlyn/zrust/commit/79cf1a1c3265963d36669d29a45b12f7b7fc0ca1) ran on an Apple M3 Max with macOS 27.0.1, Zig 0.17.1 and nightly-2026-11-24. The [host record](mir-cache/host.json) includes toolchain versions, flags and hashes of the runner, shim and fixtures. The runner, shim and Cargo downloads were ready before timing.

Each case gets isolated targets for stock, fresh analysis and MIR caching in each round. The [driver](../../scripts/bench_mir_parser.py) rotates the cases and mode order, keeps dependencies between launches within a case, and touches the root before each non-cold group. That forces a normal timestamp-based stock rebuild without changing the root bytes. The cache-enabled paths use Cargo content fingerprints. Incremental compilation is off. Stock builds the real library and links the oracle. The two MIR modes must produce no root archive.

The harness waited up to two seconds for a one-second window with at least 75% CPU idle before each triple. It kept all groups on timeout. CPU idle ranged from 0.00% to 64.58% with a median of 32.70% before each group and from 0.01% to 61.96% with a median of 19.87% during the group, including the workload. None of the 90 groups met both [earlier thresholds](../../scripts/bench_mir.py) of 75% before and 70% during. The CSV field `accepted` records correctness. Background load makes these timings unsuitable for a general speed claim.

Follow the [checkout instructions](../MIR_RUN.md#cargo-library-mode) and set `RA` to the absolute path of the clean pinned checkout. Use a new output directory. The test command runs one round across all three cases.

```sh
mise install
mise run test-mir
mise run test-mir-cache -- --source "$RA"
mise run bench-mir-cache -- --source "$RA" --rounds 9 --idle-wait 2 --out target/mir-cache
```
