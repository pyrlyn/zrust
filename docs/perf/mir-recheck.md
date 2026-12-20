---
title: Rechecking library edits without Cargo on rust-analyzer
tags:
  - zrust
  - research
---

# Rechecking library edits without Cargo on rust-analyzer

T67 skipped Cargo in all 18 edits to the selected library and ran rustc each time. Median time to the first answer fell from 805.7 to 498.9 ms for stdx and from 752.4 to 391.5 ms for the parser with ZJIT. T67 finished the full table in 563.9 and 431.5 ms respectively at the median. The [host was busy](#conditions-and-reproduction) throughout the series. No comparison met both idle thresholds.

The nine dependency edits all went back through Cargo. T67 produced the first answer earlier than T66 in four of those nine pairs. Neither the dependency case nor cold startup shows a consistent advantage.

## Which edit can skip Cargo?

The [T67 differential](../../scripts/bench_mir_recheck.py) runs three cases from a private copy of rust-analyzer [ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). In two cases the edited file belongs to the selected library. In the third it belongs to a dependency. The [edit generator](../../scripts/bench_mir_adapter.py) and [checked MIR harness](../../scripts/bench_mir_cache.py) require the answer to change at exactly one input, U+00A0.

| Selected root | Source change | True answers before and after | What T67 must do |
| --- | --- | ---: | --- |
| [stdx::char_has_case](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) | Append a disjunct to the root body. | 4,766 → 4,767 | Recheck with rustc and bind the same adapter for the two core character predicates. |
| [parser::is_rust_whitespace](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) | Add U+00A0 in the local [is_whitespace](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295) leaf. | 11 → 12 | Recheck with rustc and promote the edited leaf with ZJIT. |
| [Parser caller](../../tests/mir/keep.rs) | Make the identical parser edit. This test crate negates a native dependency call. | 1,112,053 → 1,112,052 | Use Cargo, rebuild the dependency and the adapter, analyze the caller and bind again. |

The [stock oracle](../../tests/mir/whitespace.rs) and both runners produced identical tables in all 108 comparisons. Each process emitted 1,112,064 bytes, one per Unicode scalar. The [raw rows](mir-recheck/raw.csv) give the digest of each table. All ten previously measured case and source combinations match the [T66 data](mir-warm/raw.csv). For the new direct parser edit the digest is `84689886a3692ad576effc4644663c1754c8692817369790603ef5eceea7604d`.

## What ran in a new process

Both runners use the [same binary](mir-recheck/host.json), private MIR storage, `--warm` and the adapter cache for imports. T67 also sets [`--recheck`](../MIR_RUN.md#rechecking-edits-without-cargo) on every launch. The [parent](../../scripts/bench_mir_parser.py) deletes the previous Cargo timing report before each process. It checks whether Cargo writes a new one, verifies compiler and cache events, records child peak RSS and rejects a runner-produced archive for the selected root.

| Runner | Cargo launches | Direct rustc analyses | Repeats without child processes | Total root analyses |
| --- | ---: | ---: | ---: | ---: |
| T66 | 54 | 0 | 54 | 54 |
| T67 | 36 | 18 | 54 | 54 |

The [local tests](../../scripts/test_mir.py) observe the executables independently. Each supported edit has one rustc invocation with the MIR backend and a disabled linker. There is no compiler probe, Cargo command or change to the Cargo target files. Type and borrow errors, unsupported MIR, newly observed environment inputs and an edit during analysis all stop before execution. Corrupt entries, changed dependencies and missing source evidence exercise the ordinary Cargo path.

In each runner mode, all 36 direct parser launches recorded the first native return at entry 33, U+0020, followed by a completed sweep with 1,112,032 native calls in total. The [trace checks](../../scripts/bench_mir_parser.py) require a fresh promotion after 32 interpreted entries. Both [native import cases](../../scripts/bench_mir_native.py) run with `--no-jit`. Per runner there were 45 adapter hits and 27 builds. Each stdx run used 1,112,064 lowercase calls and 1,109,324 uppercase calls. Each parser caller run used 1,112,064 native parser calls.

## Time to the first answer

The parent starts its clock before invoking the command and observes U+0000 on stderr. That input is unchanged by the edit. The [complete sweep](#time-to-complete-the-table) includes the changed byte and the buffered output. Timings below are median [minimum, maximum] in milliseconds over nine rounds unless marked MiB. See the [summary by metric](mir-recheck/summary.csv).

| Case | State | Stock Rust | T66 | T67 |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 4,720.8 [4,125.5, 8,181.8] | 4,211.9 [4,115.1, 10,512.7] | 4,174.7 [4,080.4, 11,692.6] |
| stdx | Prepared | 911.3 [859.0, 4,226.7] | 181.8 [144.2, 836.7] | 171.5 [155.8, 225.2] |
| stdx | Edit | 1,031.9 [977.4, 3,554.4] | 805.7 [732.9, 1,661.0] | 498.9 [409.6, 941.5] |
| stdx | After edit | 1,234.9 [882.9, 2,221.9] | 193.5 [154.6, 528.7] | 178.1 [154.5, 407.5] |
| Parser caller | Cold | 6,325.0 [6,175.2, 13,508.7] | 7,215.2 [6,343.1, 14,879.5] | 8,232.9 [6,435.2, 12,899.7] |
| Parser caller | Prepared | 612.1 [528.9, 1,084.0] | 279.1 [233.9, 904.4] | 268.1 [225.4, 529.8] |
| Parser caller | Edit | 1,183.3 [1,102.4, 1,730.4] | 1,594.1 [1,389.2, 2,010.9] | 1,589.2 [1,369.8, 2,457.3] |
| Parser caller | After edit | 550.6 [514.5, 988.9] | 268.1 [217.2, 603.3] | 265.6 [207.8, 527.7] |
| Parser with ZJIT | Cold | 6,446.9 [6,040.7, 12,020.3] | 7,275.3 [5,603.2, 12,318.3] | 6,841.9 [5,709.6, 10,011.2] |
| Parser with ZJIT | Prepared | 927.9 [862.2, 1,670.5] | 111.2 [88.0, 240.4] | 96.7 [80.7, 178.8] |
| Parser with ZJIT | Edit | 1,031.5 [976.4, 1,593.4] | 752.4 [721.6, 1,961.1] | 391.5 [361.5, 860.1] |
| Parser with ZJIT | After edit | 934.7 [876.1, 1,355.1] | 102.4 [93.3, 202.4] | 84.2 [77.5, 160.2] |

The following paired differences subtract T67 from T66 within each round. Positive values indicate an earlier first answer in T67.

| Case | State | T67 earlier | Paired saving in ms |
| --- | --- | ---: | ---: |
| stdx | Cold | 6/9 | 28.1 [-1,179.9, 706.2] |
| stdx | Prepared | 4/9 | -6.3 [-27.9, 665.2] |
| stdx | Edit | 9/9 | 309.0 [198.8, 809.0] |
| stdx | After edit | 7/9 | 28.2 [-68.6, 184.0] |
| Parser caller | Cold | 1/9 | -930.9 [-4,271.4, 1,979.8] |
| Parser caller | Prepared | 5/9 | 30.7 [-130.2, 636.3] |
| Parser caller | Edit | 4/9 | -25.3 [-602.2, 346.2] |
| Parser caller | After edit | 5/9 | 2.6 [-54.9, 328.0] |
| Parser with ZJIT | Cold | 5/9 | 34.7 [-766.2, 2,307.1] |
| Parser with ZJIT | Prepared | 5/9 | 3.6 [-35.5, 145.2] |
| Parser with ZJIT | Edit | 9/9 | 360.1 [258.7, 1,435.5] |
| Parser with ZJIT | After edit | 8/9 | 14.8 [-17.8, 42.2] |

## Where the edit time went

| Stage | Unit | stdx | Parser caller | Parser with ZJIT |
| --- | --- | ---: | ---: | ---: |
| T67 cold dependencies | ms | 3,240.0 [3,150.0, 9,140.0] | 7,200.0 [5,570.0, 11,230.0] | 5,810.0 [4,970.0, 8,640.0] |
| T67 cold adapter build | ms | 99.5 [92.5, 434.5] | 125.3 [98.4, 579.0] | — |
| Stock Cargo build | ms | 656.8 [607.4, 1,942.8] | 801.8 [739.8, 1,291.0] | 671.6 [623.7, 1,022.5] |
| Stock oracle compile and link | ms | 194.8 [181.0, 1,424.6] | 202.8 [169.8, 262.3] | 186.5 [170.8, 542.4] |
| Run the linked oracle | ms | 206.7 [199.0, 212.1] | 201.3 [198.2, 226.6] | 196.8 [191.9, 205.3] |
| T66 through MIR envelope | ms | 629.5 [572.4, 1,336.0] | 1,129.4 [960.9, 1,410.1] | 664.5 [633.1, 1,024.6] |
| T67 through MIR envelope | ms | 302.2 [232.6, 553.9] | 1,111.6 [933.3, 1,574.1] | 304.9 [278.5, 590.6] |
| T67 input and cache checks | ms | 74.6 [54.1, 137.5] | 107.4 [88.2, 246.2] | 92.5 [77.2, 158.8] |
| T67 isolated rustc run | ms | 217.6 [178.4, 416.3] | 0.0 [0.0, 0.0] | 211.8 [200.4, 431.8] |
| T67 MIR export inside rustc | ms | 4.2 [3.6, 5.5] | 4.1 [3.3, 7.0] | 0.2 [0.2, 0.2] |
| T67 decode and validate | ms | 0.048 [0.046, 0.112] | 0.500 [0.393, 0.639] | 0.048 [0.042, 0.050] |
| T67 first VM step | ms | 493.5 [405.1, 930.6] | 1,584.3 [1,365.3, 2,450.2] | 387.1 [357.6, 853.1] |
| T67 native binding | ms | 86.7 [75.2, 122.6] | 356.2 [338.2, 844.6] | — |
| T67 adapter build within binding | ms | 0.0 [0.0, 0.0] | 118.8 [100.6, 346.1] | — |
| T67 MIR publication | ms | 0.470 [0.453, 1.402] | 0.451 [0.352, 0.601] | 0.453 [0.345, 1.017] |
| T67 verification and index write | ms | 74.2 [60.6, 288.3] | 96.4 [88.9, 227.6] | 84.4 [78.6, 261.1] |
| T67 JIT compilation | ms | — | — | 0.083 [0.079, 0.094] |
| T67 promotion pause | ms | — | — | 0.091 [0.086, 0.101] |
| T67 after promotion | ms | — | — | 39.5 [37.7, 53.2] |
| T67 after first answer | ms | 64.4 [62.4, 89.6] | 48.1 [44.1, 63.1] | — |
| T66 runner peak | MiB | 5.5 [5.5, 5.6] | 5.9 [5.9, 5.9] | 5.6 [5.6, 5.6] |
| T67 runner peak | MiB | 6.8 [6.4, 6.8] | 5.9 [5.9, 5.9] | 6.0 [6.0, 6.1] |
| T66 child peak | MiB | 163.3 [163.2, 163.5] | 175.3 [175.2, 175.6] | 152.3 [152.3, 152.4] |
| T67 child peak | MiB | 166.2 [166.0, 166.9] | 175.4 [175.2, 175.5] | 155.8 [155.0, 155.9] |

The first two rows cover cold startup. All remaining rows cover the launch immediately after the edit. The stages overlap. The [direct rustc interval](../../src/mir/recheck.zig) includes private directory setup, the compiler, export, dep-info verification and cleanup. The [frontend event](../../src/mir_main.zig) includes the initial checks and compiler work. Native binding includes any adapter build. The [final checks and index write](../../src/mir/warm.zig) happen after binding and before the first VM step. The JIT pause includes compilation. A dash marks a metric that does not apply. Process peaks are separate high-water marks.

The median direct check took 217.6 ms for stdx and 211.8 ms for the parser. Input verification before and after the check still costs tens of milliseconds per pass, while median MIR publication took less than 0.5 ms. The parser's median promotion pause was 0.091 ms. The difference in time to the first answer precedes promotion.

Cold launches still ran Cargo. Dependency work alone spanned a median 3.24 seconds for stdx, 7.20 seconds for the parser caller and 5.81 seconds for the direct parser. These intervals span the first dependency start through the last completion and may overlap the root unit. On a dependency edit the caller also paid for a fresh adapter within binding.

## Time to complete the table

| Case | State | Stock Rust | T66 | T67 |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 4,739.9 [4,145.0, 8,205.8] | 4,269.0 [4,176.7, 10,615.7] | 4,233.7 [4,137.6, 11,772.7] |
| stdx | Prepared | 930.4 [878.0, 4,252.7] | 254.3 [201.6, 917.8] | 229.5 [213.0, 300.7] |
| stdx | Edit | 1,052.1 [996.9, 3,579.4] | 902.3 [798.5, 1,748.9] | 563.9 [473.2, 1,031.9] |
| stdx | After edit | 1,260.6 [902.9, 2,254.3] | 277.1 [219.5, 625.0] | 242.1 [219.2, 502.9] |
| Parser caller | Cold | 6,340.4 [6,190.9, 13,526.7] | 7,263.6 [6,388.8, 14,939.5] | 8,276.7 [6,480.5, 13,046.7] |
| Parser caller | Prepared | 629.3 [544.3, 1,104.8] | 328.6 [283.0, 961.2] | 324.9 [275.4, 587.2] |
| Parser caller | Edit | 1,201.9 [1,119.7, 1,752.4] | 1,646.7 [1,434.4, 2,074.0] | 1,637.5 [1,414.6, 2,521.2] |
| Parser caller | After edit | 568.3 [531.3, 1,011.0] | 315.9 [267.4, 659.5] | 314.1 [253.0, 572.5] |
| Parser with ZJIT | Cold | 6,461.8 [6,055.4, 12,040.6] | 7,325.4 [5,642.1, 12,365.9] | 6,899.7 [5,749.1, 10,056.3] |
| Parser with ZJIT | Prepared | 942.9 [877.0, 1,688.8] | 149.7 [128.2, 279.3] | 135.5 [120.6, 229.3] |
| Parser with ZJIT | Edit | 1,047.3 [991.5, 1,611.6] | 792.1 [761.7, 2,050.2] | 431.5 [400.8, 911.7] |
| Parser with ZJIT | After edit | 949.7 [891.6, 1,373.9] | 141.7 [133.8, 255.3] | 125.8 [117.5, 209.9] |

## Conditions and reproduction

The [measured revision](https://github.com/pyrlyn/zrust/commit/7e157bdbcada17d4fd70458e13cc50c64d17d987) used Apple M3 Max, macOS 27.0.1, Zig 0.17.1, nightly-2026-11-24 and [ZJIT 0.4.0](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2). The [host record](mir-recheck/host.json) gives compiler revisions, flags, fixture hashes and executable hashes. These measurements cover selected functions on Apple Silicon. The language server is never launched.

The [harness](../../scripts/bench_mir_parser.py) rotates case and mode order. Each round starts with empty targets and private caches per case and mode. The runner, shim, toolchain and downloaded Cargo dependencies are ready. Prepared runs retain built dependencies. The edit changes the source in place. After edit repeats that new version. The harness touches the root before each non-cold group so stock Cargo compiles the selected library. Stock times include building and linking the oracle. The separate launch row times the already linked binary. All modes use one Cargo job, no incremental compilation, optimization level zero, debug assertions, wrapping overflow, abort on panic and disabled MIR inlining. The runners request Cargo content fingerprints when using Cargo.

The [CPU sampler](../../scripts/bench_mir.py) observed median idle CPU of 40.22% [0.00%, 75.11%] in the second before a triple and 31.89% [0.02%, 68.54%] during it, including the workload. **0 of 108 triples** met both the 75% pre-run and 70% in-run thresholds. The harness kept every group. The `accepted` column denotes correctness. These figures describe this run under load. A quiet-host effect size remains unmeasured.

Start with the [pinned clean checkout](../MIR_RUN.md#cargo-library-mode) and its downloaded dependencies. Set `RA` to that checkout's absolute path. Use a new output directory. The test command runs all four states for each case once.

```sh
mise install
mise run test-mir
CARGO_BUILD_JOBS=1 mise run test-mir-recheck -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run bench-mir-recheck -- --source "$RA" --rounds 9 --idle-wait 1 --out target/mir-recheck
```
