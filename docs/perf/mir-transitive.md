---
title: Rechecking a transitive rust-analyzer edit without Cargo
tags:
  - zrust
  - research
---

# Rechecking a transitive rust-analyzer edit without Cargo

After changing the body of `stdx::char_has_case`, T69 rebuilt stdx and parser, rechecked the MIR caller and built a fresh native adapter **without Cargo in 18 of 18 edits**. T69 finished before T68 in all 18 edit pairs. With the upstream parser, median time through the full table fell from 1,981.5 to 1,362.8 ms. With the extra call it fell from 2,035.9 to 1,408.4 ms. Cold and unchanged launches showed no consistent benefit. Only 3 of 72 groups met both CPU idle thresholds. The timings describe a busy host. These measurements cover the [checked library runner](../MIR_RUN.md#rechecking-a-transitive-dependency-without-cargo) on Apple Silicon.

## What changes in the fixture

The [measured revision](https://github.com/pyrlyn/zrust/commit/a54cb6c5c1724c765c8e5e29d982728c7c9d7a40) uses a temporary archive of [rust-analyzer ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). The upstream [parser manifest](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/Cargo.toml) already depends on stdx. Its [whitespace predicate](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) calls only a local helper, so changing stdx would otherwise leave the answer unchanged.

Before any measured launches the [fixture](../../scripts/bench_mir_transitive.py) adds a [caller](../../tests/mir/keep.rs) to the workspace and extends the parser expression to `frontmatter::is_whitespace(c) || stdx::char_has_case(c)`. All three modes see this same source. The caller negates the result. The workspace and locked dependencies come from the pinned project. This is an instrumented parser predicate. The benchmark does not launch the language server.

Only the body of [stdx::char_has_case](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) changes between prepared and edited launches. The [edit](../../scripts/bench_mir_cache.py) appends `|| c == '\u{00A0}'` to the existing lowercase and uppercase checks. Neither the caller nor the parser source bytes change at that point.

For the control, `--upstream-parser` leaves the entire parser crate untouched. The caller still invokes its actual whitespace predicate. We apply the same edit to stdx, which must still invalidate both compiled dependencies, the caller MIR and the adapter. None of the 1,112,064 answers should change. The two series were measured separately. Compare modes within a series.

## Correctness and invalidation

The [harness](../../scripts/bench_mir_parser.py) requires successful exit and compares every output byte against the [stock oracle](../../tests/mir/whitespace.rs). All 216 tables matched across all 1,112,064 valid Unicode scalars.

- With the extra call, the [stock check](../../scripts/bench_mir_adapter.py) independently requires the exact planned change at U+00A0. The number of true answers changed from 1,107,287 to 1,107,286.
- With the upstream parser, all 108 tables had 1,112,053 true answers. Their digests also match the unedited [T68 tables](mir-deps/raw.csv).

The [raw rows with the extra call](mir-transitive/raw.csv) and [upstream rows](mir-transitive/upstream/raw.csv) include table digests, trace counters, Cargo units, stage timings, cache footprints and process peaks.

Both MIR modes use `--no-jit` and the same [native contract](../MIR_RUN.md#native-dependencies). Each made 1,112,064 calls to the parser through the adapter per launch. The caller runs in the interpreter. The parser and stdx run as native Rust. No MIR launch produced a caller archive. ZJIT promotion is outside this experiment.

| State | T68 with `--warm --recheck --recheck-deps` | T69 adding [`--recheck-transitive=stdx`](../MIR_RUN.md#rechecking-a-transitive-dependency-without-cargo) |
| --- | --- | --- |
| Cold | Cargo builds dependencies and the runner builds the adapter. | The runner also records evidence of the compiler invocations for the dependency chain. |
| Prepared | Reuse checked MIR and adapter. | Same, with the transitive inputs checked. |
| Edit | Cargo schedules stdx, parser and the caller. | No Cargo. rustc builds stdx and parser, checks the caller and builds the adapter. |
| After edit | Reuse the new entries. | Reuse the new entries and both private dependency pairs. |

In each series, all nine T69 edits reported `cargo_runs=0 dep_analyses=2 rechecked=1 root_analyses=1 mir_hit=0` and an adapter miss. Each produced two new `.zmd` files, one new `.zmc` and one new `.zma`. The harness deletes the previous Cargo timing report and checks for a new one on every invocation. No T69 edit produced one. All 36 unchanged T69 launches showed zero child RSS, zero compiler work and both cache hits. T68 returned to Cargo for all 18 transitive edits.

The [runner tests](../../scripts/test_mir.py) also observe process arguments and compare files in the Cargo target. One test uses a non-inlined native call and a constant folded through both caller and parser. Either stale half changes the answer. Tests cover repeated edits with preserved mtimes, later parser and caller edits, compiler failures, concurrent writes, a transient search input, damaged entries, multiple consumers and combined edits. The [graph check](../../src/mir/project.zig) limits this optimization to a single verified chain.

## Elapsed time

Values are median [minimum, maximum] in milliseconds over nine rounds. Each paired difference subtracts T69 from T68 in the same round. Positive values favor T69. The [extra-call summary](mir-transitive/summary.csv) and [upstream summary](mir-transitive/upstream/summary.csv) retain the timing distributions in nanoseconds.

### First answer

The parent starts timing before invoking the command and observes the answer for U+0000 on stderr. That answer is the same in both source states.

#### Parser with the extra call

| State | Stock Rust | T68 | T69 | T69 earlier than T68 | Paired T68 minus T69 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 6,520.5 [6,372.5, 6,864.7] | 6,819.8 [6,501.3, 7,021.7] | 6,819.9 [6,676.2, 7,096.0] | 3/9 | -89.8 [-276.3, 188.0] |
| Prepared | 596.5 [554.8, 677.4] | 256.3 [246.9, 281.3] | 266.3 [251.6, 469.3] | 4/9 | -8.5 [-218.4, 11.2] |
| Edit | 1,631.5 [1,585.1, 1,726.7] | 1,983.1 [1,857.6, 2,138.9] | 1,356.2 [1,308.0, 1,451.7] | 9/9 | 603.6 [481.5, 687.2] |
| After edit | 567.9 [535.4, 635.0] | 271.0 [243.2, 317.9] | 297.8 [251.7, 315.3] | 3/9 | -26.8 [-66.9, 38.8] |

#### Upstream parser

| State | Stock Rust | T68 | T69 | T69 earlier than T68 | Paired T68 minus T69 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 6,484.6 [6,336.1, 7,280.9] | 6,714.5 [6,564.5, 7,320.1] | 6,734.3 [6,662.8, 9,059.4] | 3/9 | -56.4 [-1,739.2, 133.6] |
| Prepared | 615.3 [541.9, 717.7] | 256.4 [214.5, 299.1] | 266.1 [236.5, 322.6] | 1/9 | -22.0 [-69.1, 49.6] |
| Edit | 1,604.0 [1,552.7, 1,689.3] | 1,937.2 [1,826.5, 2,077.0] | 1,318.5 [1,281.9, 1,345.7] | 9/9 | 610.5 [501.7, 758.5] |
| After edit | 584.1 [532.2, 632.9] | 263.9 [240.4, 499.0] | 265.8 [244.3, 493.0] | 3/9 | -2.1 [-46.8, 27.7] |

### Complete table

This measures through process exit, including output of the changed U+00A0 byte.

#### Parser with the extra call

| State | Stock Rust | T68 | T69 | T69 earlier than T68 | Paired T68 minus T69 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 6,546.0 [6,396.9, 6,889.3] | 6,872.4 [6,555.3, 7,073.6] | 6,872.8 [6,728.7, 7,151.1] | 3/9 | -91.0 [-278.8, 186.8] |
| Prepared | 620.3 [578.0, 701.6] | 309.4 [301.2, 333.4] | 323.2 [304.1, 523.0] | 4/9 | -8.4 [-220.8, 12.3] |
| Edit | 1,656.5 [1,608.5, 1,751.7] | 2,035.9 [1,909.9, 2,191.6] | 1,408.4 [1,361.0, 1,508.9] | 9/9 | 598.7 [481.4, 685.8] |
| After edit | 591.5 [559.9, 659.8] | 323.6 [295.9, 373.6] | 352.3 [305.2, 370.5] | 3/9 | -29.2 [-67.1, 39.1] |

#### Upstream parser

| State | Stock Rust | T68 | T69 | T69 earlier than T68 | Paired T68 minus T69 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 6,499.8 [6,351.4, 7,296.1] | 6,775.4 [6,609.0, 7,365.1] | 6,778.0 [6,705.6, 9,109.3] | 3/9 | -54.7 [-1,744.1, 133.0] |
| Prepared | 630.6 [557.4, 733.5] | 300.3 [258.6, 343.1] | 311.9 [283.7, 367.9] | 1/9 | -25.2 [-69.0, 45.6] |
| Edit | 1,619.2 [1,568.0, 1,705.0] | 1,981.5 [1,870.6, 2,121.4] | 1,362.8 [1,326.7, 1,388.7] | 9/9 | 610.2 [501.4, 758.6] |
| After edit | 599.5 [547.0, 648.3] | 309.2 [284.0, 542.6] | 310.4 [288.4, 536.7] | 4/9 | -1.0 [-46.5, 33.3] |

## Costs of a restart

### Parser with the extra call

| Stage | Unit | Stock Rust | T68 | T69 |
| --- | --- | ---: | ---: | ---: |
| Cold dependency work | ms | 5,830.0 [5,690.0, 6,110.0] | 5,840.0 [5,630.0, 6,120.0] | 5,890.0 [5,760.0, 6,070.0] |
| Cargo build | ms | 1,237.2 [1,197.4, 1,264.2] | — | — |
| Oracle compile and link | ms | 206.9 [184.1, 275.8] | — | — |
| Run the linked oracle | ms | 211.7 [203.8, 221.4] | — | — |
| Dependency work through Cargo | ms | 930.0 [900.0, 940.0] | 930.0 [910.0, 990.0] | — |
| Cargo stdx unit | ms | 430.0 [420.0, 450.0] | 440.0 [430.0, 480.0] | — |
| Cargo parser unit | ms | 480.0 [480.0, 510.0] | 490.0 [470.0, 530.0] | — |
| Caller unit through Cargo | ms | 50.0 [50.0, 70.0] | 100.0 [90.0, 140.0] | — |
| Through MIR envelope | ms | — | 1,501.8 [1,419.7, 1,565.2] | 870.7 [813.2, 930.3] |
| Warm checks | ms | — | 109.6 [95.0, 125.6] | 126.0 [101.9, 152.6] |
| Both dependencies directly | ms | — | 0.0 [0.0, 0.0] | 623.5 [595.0, 709.1] |
| Direct stdx compilation | ms | — | — | 302.0 [269.1, 343.3] |
| Direct parser compilation | ms | — | — | 335.4 [318.9, 385.9] |
| Direct caller analysis | ms | — | 0.0 [0.0, 0.0] | 97.7 [88.9, 130.3] |
| MIR export within root analysis | ms | — | 3.6 [3.5, 4.0] | 3.8 [3.5, 4.0] |
| Decode and validate | ms | — | 0.555 [0.320, 1.730] | 0.045 [0.041, 0.080] |
| Native binding | ms | — | 364.2 [333.0, 468.1] | 369.2 [341.7, 415.4] |
| Adapter build within binding | ms | — | 111.8 [103.4, 128.2] | 111.5 [104.8, 122.6] |
| Write MIR | ms | — | 0.515 [0.281, 1.674] | 0.321 [0.206, 0.528] |
| Verify and publish index and artifacts | ms | — | 111.5 [99.8, 140.6] | 137.5 [122.9, 148.3] |
| First VM step | ms | — | 1,978.0 [1,852.9, 2,134.1] | 1,351.9 [1,303.1, 1,446.8] |
| After first answer | ms | — | 52.1 [51.7, 53.7] | 52.9 [51.7, 56.6] |
| Runner peak | MiB | — | 6.906 [6.891, 6.938] | 11.484 [11.484, 11.516] |
| Child peak | MiB | — | 175.125 [174.953, 175.250] | 191.031 [190.062, 191.562] |
| Private dependency pairs | MiB | — | 0.000 [0.000, 0.000] | 4.144 [4.144, 4.144] |
| Total adapter cache | MiB | — | 0.847 [0.847, 0.847] | 0.847 [0.847, 0.847] |
| Total MIR cache excluding index and dependency | MiB | — | 0.008 [0.008, 0.008] | 0.007 [0.007, 0.007] |
| Warm index | MiB | — | 0.045 [0.045, 0.045] | 0.055 [0.055, 0.055] |

### Upstream parser

| Stage | Unit | Stock Rust | T68 | T69 |
| --- | --- | ---: | ---: | ---: |
| Cold dependency work | ms | 5,770.0 [5,670.0, 6,440.0] | 5,810.0 [5,660.0, 6,350.0] | 5,800.0 [5,750.0, 7,840.0] |
| Cargo build | ms | 1,221.8 [1,176.2, 1,264.6] | — | — |
| Oracle compile and link | ms | 189.6 [171.0, 231.8] | — | — |
| Run the linked oracle | ms | 212.0 [200.6, 221.1] | — | — |
| Dependency work through Cargo | ms | 920.0 [880.0, 980.0] | 920.0 [900.0, 990.0] | — |
| Cargo stdx unit | ms | 430.0 [410.0, 450.0] | 430.0 [420.0, 440.0] | — |
| Cargo parser unit | ms | 480.0 [470.0, 540.0] | 490.0 [480.0, 550.0] | — |
| Caller unit through Cargo | ms | 50.0 [50.0, 50.0] | 90.0 [80.0, 100.0] | — |
| Through MIR envelope | ms | — | 1,445.5 [1,389.7, 1,619.3] | 844.3 [787.5, 876.0] |
| Warm checks | ms | — | 95.7 [85.7, 193.2] | 114.2 [97.4, 137.7] |
| Both dependencies directly | ms | — | 0.0 [0.0, 0.0] | 620.7 [583.1, 671.1] |
| Direct stdx compilation | ms | — | — | 293.9 [270.1, 353.6] |
| Direct parser compilation | ms | — | — | 328.1 [313.0, 359.8] |
| Direct caller analysis | ms | — | 0.0 [0.0, 0.0] | 101.7 [88.5, 123.9] |
| MIR export within root analysis | ms | — | 3.6 [3.5, 4.6] | 3.7 [3.6, 4.1] |
| Decode and validate | ms | — | 0.434 [0.373, 0.679] | 0.044 [0.041, 0.057] |
| Native binding | ms | — | 351.2 [332.2, 459.1] | 346.5 [330.6, 376.9] |
| Adapter build within binding | ms | — | 110.8 [97.9, 118.1] | 107.7 [102.2, 119.9] |
| Write MIR | ms | — | 0.393 [0.333, 0.618] | 0.283 [0.245, 0.367] |
| Verify and publish index and artifacts | ms | — | 103.6 [97.8, 124.4] | 119.7 [107.2, 127.4] |
| First VM step | ms | — | 1,932.0 [1,822.3, 2,068.8] | 1,313.6 [1,277.1, 1,340.7] |
| After first answer | ms | — | 43.6 [42.6, 46.4] | 43.4 [42.4, 44.5] |
| Runner peak | MiB | — | 6.047 [6.031, 6.062] | 10.172 [10.172, 10.203] |
| Child peak | MiB | — | 175.281 [175.141, 175.406] | 190.750 [190.328, 191.156] |
| Private dependency pairs | MiB | — | 0.000 [0.000, 0.000] | 4.130 [4.130, 4.130] |
| Total adapter cache | MiB | — | 0.036 [0.036, 0.036] | 0.036 [0.036, 0.036] |
| Total MIR cache excluding index and dependency | MiB | — | 0.008 [0.008, 0.008] | 0.007 [0.007, 0.007] |
| Warm index | MiB | — | 0.045 [0.045, 0.045] | 0.055 [0.055, 0.056] |

Only the first row of each table measures cold launches. All other rows refer to the edit. Stages overlap. A dash denotes unavailable or inapplicable data. Cargo reports dependency spans and individual unit durations. The [runner](../../src/mir_main.zig) reports cumulative times to MIR receipt and the first VM step. The direct parser interval subtracts `transitive_recheck_ns` from `dep_recheck_ns` within each row. Direct compilation includes private file handling and input checks. Native binding includes building and linking the adapter. The final [verification and publication](../../src/mir/warm.zig) includes deferred adapter publication and the two private pairs on the transitive path. MIR publication is separate. Process peaks are independent. Cache sizes include previous entries.

With the extra call, median time through receipt of caller MIR fell from 1,501.8 to 870.7 ms. Direct stdx compilation took 302.0 ms, parser compilation 335.4 ms and caller analysis 97.7 ms at their respective medians. Native binding still took 369.2 ms. The direct path changes how rustc runs as well as removing Cargo scheduling. These intervals cannot isolate Cargo's CPU time.

That edit retained 4.144 MiB for two private pairs. The median runner peak rose from 6.906 to 11.484 MiB and the median child peak from 175.125 to 191.031 MiB. The subsequent unchanged launch still checks and reads the private pairs. Median completion time for that launch went from 323.6 to 352.3 ms. Cold runs still need a Cargo build. The T69 cold dependency span alone had a median of 5,890 ms.

The upstream parser showed a similar timing pattern. Time through receipt of caller MIR fell from 1,445.5 to 844.3 ms at the median. Both private builds together took 620.7 ms and caller analysis took 101.7 ms. Binding took 346.5 ms. The next unchanged launch completed in 310.4 ms at the median versus 309.2 ms with T68.

## Host and reproduction

The [first host record](mir-transitive/host.json) and [control record](mir-transitive/upstream/host.json) contain the revisions, compiler flags, target and SHA-256 hashes of the runner, shim, build manifest and fixtures. The run used an Apple M3 Max on macOS 27.0.1, Zig 0.17.1, nightly-2026-11-24 and the build's pinned [ZJIT](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2). The toolchain, runner, shim and downloaded dependencies were ready before timing.

The [benchmark loop](../../scripts/bench_mir_parser.py) rotates mode order and gives each mode its own target and caches. Every round starts empty. The prepared launch retains the initial artifacts. The edit runs in place. The fourth launch repeats that source. The harness touches the caller before non-cold groups to make stock Cargo check it again. Stock includes building the library, compiling and linking the oracle and running it. The table also isolates the linked oracle's runtime. All modes use one Cargo job, incremental compilation off and the same caller flags for optimization level zero, debug assertions, wrapping overflow, panic abort and disabled MIR inlining. The two runner modes use Cargo content fingerprints.

The [CPU sampler](../../scripts/bench_mir.py) measures idle CPU in the preceding second and during each three-mode group, including the workload. The harness waited up to two seconds before each group. The `accepted` column denotes correctness. No measured group was discarded.

| Parser | Idle before, % | Idle during, % | At least 75% before and 70% during |
| --- | ---: | ---: | ---: |
| With extra call | 66.83 [30.88, 81.74] | 58.09 [37.71, 74.23] | 2/36 |
| Upstream | 51.09 [21.43, 85.68] | 44.12 [14.33, 75.19] | 1/36 |

Only one of the 18 edit groups reached both thresholds. No quiet-host effect size can be inferred from this series.

Prepare a [clean pinned checkout](../MIR_RUN.md#cargo-library-mode) with locked dependencies fetched. Set `RA` to its absolute path and use a new output directory.

```sh
mise install
mise run test-mir
CARGO_BUILD_JOBS=1 mise run test-mir-transitive -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run test-mir-transitive -- --source "$RA" --upstream-parser
CARGO_BUILD_JOBS=1 mise run bench-mir-transitive -- --source "$RA" --rounds 9 --idle-wait 2 --out target/mir-transitive
CARGO_BUILD_JOBS=1 mise run bench-mir-transitive -- --source "$RA" --rounds 9 --idle-wait 2 --upstream-parser --out target/mir-transitive/upstream
```
