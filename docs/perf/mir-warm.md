---
title: Repeat launches without Cargo on rust-analyzer
tags:
  - zrust
  - research
---

# Repeat launches without Cargo on rust-analyzer

All 45 verified repeats skipped Cargo and rustc. In each pair the T66 runner produced its first answer before the T65 runner. For the prepared parser with ZJIT, the median fell from 366.5 ms to 99.1 ms. For the native parser caller it fell from 497.9 ms to 219.8 ms, and for stdx from 436.9 ms to 158.2 ms.

The tradeoff appears on changes. T66 took longer in 17 of 18 edit pairs. The following launch reused the updated entries in every case. Cold startup showed no consistent advantage. The [host was busy](#conditions-and-reproduction) and the comparison uses one Cargo job for all three modes.

## What ran

The [T66 harness](../../scripts/bench_mir_warm.py) reuses the [T65 differential](../../scripts/bench_mir_cache.py) and a private archive of rust-analyzer [ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). Each launch returns one byte per Unicode scalar in order. The [parent](../../scripts/bench_mir_parser.py) compares all 1,112,064 bytes against the [stock Rust oracle](../../tests/mir/whitespace.rs).

| Case | Real code exercised | Expected observation |
| --- | --- | --- |
| stdx | [`stdx::char_has_case`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) calls the native core character predicates. | 1,112,064 lowercase calls and 1,109,324 uppercase calls. Adding U+00A0 to the root changes 4,766 true answers to 4,767 and preserves the adapter. |
| Parser caller | A [test caller](../../tests/mir/keep.rs) in the private workspace negates the native parser result. The [dependency edit](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295) adds U+00A0 to whitespace. | 1,112,064 native calls. The number of true answers falls from 1,112,053 to 1,112,052. Both MIR and adapter must be rebuilt. |
| Parser with ZJIT | [`parser::is_rust_whitespace`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) runs directly in the VM and promotes its local leaf. | 11 true answers. In each runner process the first native return is U+0020 at entry 33. The run completes 1,112,032 calls to newly generated code. |

Both adapter cases use `--no-jit`. Direct parser runs have no adapter. The [edit checks](../../scripts/bench_mir_adapter.py) require the stock answer to change at exactly one offset, U+00A0. The [native checks](../../scripts/bench_mir_native.py) verify call counts and the first value returned through each slot. Every runner process executes the table again.

## Evidence for skipping the tools

The [raw data](mir-warm/raw.csv) include the output digest, Cargo unit counts, cache events, execution counters, process peaks, stage times and load. All table digests agree with the [earlier measurements](mir-cache/raw.csv) for the same case and source state.

- **T65** uses `--mir-cache` and the adapter cache when required. Its 45 MIR hits skip root analysis. Cargo still runs the root wrapper.
- **T66** adds `--warm`. Its 45 first launches or edits use Cargo, analyze the root and publish the index. All 45 repeats have zero Cargo units, root analyses, export time and child peak RSS. The harness removes the previous timing report before each T66 launch and rejects a hit if Cargo recreates it. No runner launch produces a root archive.
- For each runner mode, 72 adapter launches give 45 adapter hits and 27 builds. All 36 T66 repeats with imports bind the checked image again without building it. The other nine repeats exercise fresh local ZJIT promotion.

The [local tests](../../scripts/test_mir.py) separately observe tool invocations through executable proxies. They cover transitive source edits with the original mtime, a changed compiler, Cargo configuration, features, environment, lockfile errors, changing inputs during analysis, late archives and damage to each private entry. They check concurrent publication and refusal of unsafe cache paths. See the [runner contract](../MIR_RUN.md#repeating-a-launch-without-cargo) for unsupported inputs and trust assumptions.

## Time to first answer

The parent starts its clock before invoking the command. It observes the completed U+0000 answer on stderr before the program writes its buffered table. Each time is the median [minimum, maximum] in milliseconds across nine rounds. Stock includes compiling and linking its oracle. This experiment covers selected functions, without starting the language server.

| Case | State | Stock Rust | T65 | T66 |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 4,411.7 [4,241.1, 5,415.0] | 4,267.1 [4,094.6, 4,821.2] | 4,390.8 [4,253.8, 4,701.7] |
| stdx | Prepared | 946.7 [831.5, 1,301.6] | 436.9 [398.0, 569.7] | 158.2 [144.9, 194.0] |
| stdx | Edit | 1,035.0 [934.9, 1,100.8] | 711.0 [651.3, 757.4] | 795.9 [717.5, 840.2] |
| stdx | After edit | 938.7 [886.2, 962.5] | 430.7 [399.9, 482.9] | 163.4 [147.8, 191.1] |
| Parser caller | Cold | 6,510.2 [6,367.1, 10,090.5] | 6,707.9 [6,357.3, 10,659.1] | 6,846.6 [6,342.3, 7,042.8] |
| Parser caller | Prepared | 609.9 [528.0, 931.5] | 497.9 [450.1, 782.5] | 219.8 [209.4, 380.9] |
| Parser caller | Edit | 1,245.8 [1,096.9, 2,768.1] | 1,322.2 [1,193.5, 1,650.0] | 1,497.1 [1,364.8, 2,734.2] |
| Parser caller | After edit | 583.5 [516.7, 3,013.5] | 511.6 [437.7, 1,020.1] | 233.5 [216.0, 497.5] |
| Parser with ZJIT | Cold | 6,447.4 [6,122.6, 7,866.8] | 6,071.5 [5,745.8, 6,544.1] | 6,161.2 [5,757.1, 7,385.5] |
| Parser with ZJIT | Prepared | 959.2 [923.0, 1,396.1] | 366.5 [335.3, 860.9] | 99.1 [85.5, 111.4] |

### Within each round

The paired saving is T65 time minus T66 time to the first answer for the same case, state and round. Negative values indicate extra time with T66. The cold and edit rows include the cost of collecting new evidence.

| Case | State | T66 earlier | Paired saving in ms |
| --- | --- | ---: | ---: |
| stdx | Cold | 5/9 | 13.3 [-533.3, 227.1] |
| stdx | Prepared | 9/9 | 279.6 [253.0, 410.9] |
| stdx | Edit | 0/9 | -66.1 [-118.7, -8.8] |
| stdx | After edit | 9/9 | 272.3 [239.6, 334.2] |
| Parser caller | Cold | 4/9 | -44.6 [-421.0, 3,812.5] |
| Parser caller | Prepared | 9/9 | 283.3 [228.0, 401.6] |
| Parser caller | Edit | 1/9 | -207.8 [-1,321.5, 194.3] |
| Parser caller | After edit | 9/9 | 271.6 [204.2, 667.6] |
| Parser with ZJIT | Cold | 2/9 | -63.6 [-1,314.1, 297.6] |
| Parser with ZJIT | Prepared | 9/9 | 263.4 [245.9, 753.8] |

## Where the time went

The stages below come from prepared launches except for publication. Intervals overlap. Time through the MIR envelope includes the lookup. Native binding covers snapshotting, key construction, verification and loading. The promotion pause includes scratch cleanup. The stock launch row measures the linked oracle running the entire sweep. Runner and child peaks are separate maxima. The [per-metric summary](mir-warm/summary.csv) also reports the dependency window, root compilation, adapter builds and publication after edits.

| Stage | Unit | stdx | Parser caller | Parser with ZJIT |
| --- | --- | ---: | ---: | ---: |
| Run the linked oracle | ms | 98.3 [90.9, 117.6] | 93.0 [90.3, 100.6] | 92.6 [90.1, 177.0] |
| T65 through MIR envelope | ms | 343.1 [312.0, 447.3] | 372.3 [328.8, 592.6] | 362.0 [330.4, 856.5] |
| T66 through MIR envelope | ms | 69.5 [61.2, 104.0] | 91.3 [87.1, 212.9] | 94.9 [81.2, 105.6] |
| T66 input and MIR lookup | ms | 69.5 [61.1, 103.9] | 91.2 [87.1, 212.8] | 94.8 [81.1, 105.5] |
| T66 decode and validate | ms | 0.042 [0.039, 0.049] | 0.040 [0.037, 0.045] | 0.044 [0.039, 0.047] |
| T65 native binding | ms | 92.5 [77.5, 184.0] | 120.8 [114.8, 180.5] | — |
| T66 native binding | ms | 83.4 [77.6, 88.3] | 120.7 [114.4, 161.8] | — |
| T66 index publication on cold run | ms | 66.5 [59.3, 126.5] | 93.6 [82.7, 125.4] | 99.3 [76.6, 355.0] |
| T66 first promotion pause | ms | — | — | 0.091 [0.082, 0.106] |
| T66 after promotion | ms | — | — | 38.2 [37.3, 38.9] |
| T66 after first answer | ms | 56.3 [55.4, 69.2] | 43.6 [42.5, 53.1] | — |
| T65 runner peak | MiB | 5.0 [4.9, 5.0] | 4.7 [4.7, 4.7] | 4.8 [4.8, 4.8] |
| T66 runner peak | MiB | 5.3 [5.3, 5.3] | 5.1 [5.1, 5.1] | 5.3 [5.3, 5.3] |
| T65 child peak | MiB | 72.9 [72.6, 73.2] | 73.5 [73.2, 74.5] | 73.5 [73.2, 73.7] |
| T66 child peak | MiB | 0.0 [0.0, 0.0] | 0.0 [0.0, 0.0] | 0.0 [0.0, 0.0] |

On the direct parser hit, input checks and reading MIR accounted for a median 94.8 ms. Decoding and graph validation took 0.044 ms. On the native parser caller, binding alone took 120.7 ms, including verification of the current archive. Retaining the adapter removes compilation and linking while preserving those checks. On a cold launch T66 must still run Cargo and publish the index. The median publication time ranged from 66.5 to 99.3 ms across the three cases.

## Complete sweep

The same parent times the command through process exit, including the full table write. Cells give median [minimum, maximum] in milliseconds.

| Case | State | Stock Rust | T65 | T66 |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 4,430.9 [4,260.1, 5,434.2] | 4,323.3 [4,151.9, 4,878.7] | 4,448.1 [4,310.6, 4,760.8] |
| stdx | Prepared | 965.8 [850.3, 1,320.8] | 494.5 [454.2, 625.4] | 216.3 [200.9, 263.7] |
| stdx | Edit | 1,054.1 [953.8, 1,120.3] | 774.0 [715.6, 821.8] | 859.7 [780.7, 915.0] |
| stdx | After edit | 958.2 [905.3, 982.4] | 494.7 [463.3, 545.8] | 229.1 [211.1, 255.1] |
| Parser caller | Cold | 6,525.3 [6,382.2, 10,106.2] | 6,751.9 [6,400.7, 10,702.8] | 6,891.6 [6,387.9, 7,086.6] |
| Parser caller | Prepared | 626.0 [543.0, 947.8] | 541.9 [495.0, 829.4] | 263.7 [253.1, 434.6] |
| Parser caller | Edit | 1,262.6 [1,113.7, 2,785.6] | 1,366.6 [1,239.3, 1,695.6] | 1,543.1 [1,409.5, 2,783.4] |
| Parser caller | After edit | 600.1 [533.5, 3,031.6] | 555.7 [482.6, 1,067.2] | 277.6 [260.0, 542.2] |
| Parser with ZJIT | Cold | 6,462.3 [6,137.3, 7,881.7] | 6,110.6 [5,784.2, 6,584.2] | 6,200.0 [5,795.4, 7,427.4] |
| Parser with ZJIT | Prepared | 973.7 [938.1, 1,410.8] | 404.8 [374.7, 900.5] | 137.7 [124.8, 149.5] |

## Conditions and reproduction

The [measured commit](https://github.com/pyrlyn/zrust/commit/5f43be14c775ae2acdbae789e852cec019449580) used Apple M3 Max, macOS 27.0.1, Zig 0.17.1, nightly-2026-11-24 and the [pinned ZJIT](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2). The [host record](mir-warm/host.json) includes exact versions, flags, case definitions and SHA-256 digests of the runner, shim, dependency manifest and fixtures. The runner, shim and Cargo download cache were ready before timing.

The [measurement loop](../../scripts/bench_mir_parser.py) rotates the three cases and modes. Each round starts with isolated empty targets and caches per case and mode. Prepared runs retain the first run's dependencies and any private entries. The edit changes the caller or dependency in place. After edit repeats the changed version. The harness touches the root before each non-cold group to trigger stock Cargo's timestamp check. Stock compiles the library, links the oracle and executes it on every run. Both runner modes use the same executable and Cargo content fingerprints, including the same guard for [pipelined archives](../../src/mir/inputs.zig) on the Cargo path. All modes disable incremental compilation and share the same one-job Cargo limit. This limit is specific to the measurement. The correctness test also runs with Cargo's normal scheduling.

The harness sampled idle CPU for one second before each triple and kept all groups. Idle CPU ranged from 0.44% to 69.02% with a median of 40.12% before the triples and from 0.61% to 63.99% with a median of 34.25% during them, including the workload. **0 of 90** triples met both [idle thresholds](../../scripts/bench_mir.py) of 75% before and 70% during. The `accepted` column indicates correctness. Host load limits comparisons between these timings and other runs.

Follow the [checkout instructions](../MIR_RUN.md#cargo-library-mode) and set `RA` to the absolute path of the clean pinned source. Choose a new output directory. The test runs one complete round.

```sh
mise install
mise run test-mir
mise run test-mir-warm -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run bench-mir-warm -- --source "$RA" --rounds 9 --idle-wait 1 --out target/mir-warm
```

### Earlier run with default Cargo scheduling

One complete round from the [earlier run](https://github.com/pyrlyn/zrust/commit/0b002f6a6dadd59c75e0fdc9167c3559a9b945ae) is available separately as [raw rows](mir-warm/parallel/raw.csv), [summary](mir-warm/parallel/summary.csv) and [host details](mir-warm/parallel/host.json). It used the same command without `CARGO_BUILD_JOBS`. The requested nine rounds in that host record describe the plan. The CSV holds one completed round. All 30 launches matched and all five repeats avoided Cargo.

During the next round, under severe host load, the [direct parser trace](mir-warm/parallel/bypass.txt) recorded `warm bypass: ChangedInputs` during publication. Execution completed with status zero and 1,112,032 native calls. The interrupted group did not reach the byte comparison. The [harness](../../scripts/bench_mir_parser.py) stopped because it requires publication before measuring a hit. It writes only complete rounds. The [input checks](../../src/mir/warm.zig) remained enabled. The subsequent series limits Cargo to one job per mode and keeps the two datasets separate.
