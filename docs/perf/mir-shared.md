---
title: Restarting after a shared dependency edit in rust-analyzer
tags:
  - zrust
  - research
---

# Restarting after a shared dependency edit in rust-analyzer

After an edit to `stdx::char_has_case`, T70 rebuilt both consumers, checked the MIR caller and bound a new ABI adapter **without Cargo in all 18 edits**. T70 finished before T69 in 17 of 18 paired edits. Median time through process exit with both routes observable was 1,720.9 ms for T70, 2,262.4 ms for T69 and 1,893.3 ms for stock Rust. With the upstream parser source the corresponding values were 2,150.2, 2,533.1 and 2,078.6 ms. Cold and unchanged launches showed no consistent benefit. None of the 72 groups met both idle thresholds. The timings describe a busy host.

## What the experiment checks

The [measured revision](https://github.com/pyrlyn/zrust/commit/89793959a9e324b6a85df8280c8a5e6fc4146e03) runs the [checked MIR caller](../../tests/mir/keep.rs) against a native parser in a private archive of [rust-analyzer ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). The [parser manifest](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/Cargo.toml) already lists stdx. To give stdx two consumers in this build, the [fixture](../../scripts/bench_mir_transitive.py) adds a local library named bridge that depends on stdx, then adds bridge to the parser's dependencies. The harness checks the lockfile against the original after accounting for the two test libraries and the extra edge.

```text
t63-probe (MIR) -> parser (native) -> stdx
                         |
                         +---------> bridge -> stdx (same library)
```

The [upstream predicate](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) only calls a local helper. We use two separate series to distinguish the effect on answers from the need to invalidate artifacts.

- **Both paths observable.** Before the first launch, the fixture changes the predicate to `frontmatter::is_whitespace(c) || (stdx::char_has_case(c) && bridge::has_case(c))`. The bridge makes a non-inlined forwarding call. Both paths must return true to change the result for U+00A0. The caller negates the predicate.
- **Upstream parser source.** With `--upstream-parser`, the extra dependency stays in the manifest. The parser source is unchanged and uses neither route in its whitespace predicate. Cargo and the runner must still recheck the same libraries.

Only the body of [stdx::char_has_case](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) changes between the prepared and edited launches. The [edit](../../scripts/bench_mir_cache.py) appends `|| c == '\u{00A0}'` after the lowercase and uppercase checks. Stock Rust and both MIR modes see identical source bytes within each group. These measurements cover one predicate and its caller. They do not measure language server startup.

## Correctness and cache behavior

The [harness](../../scripts/bench_mir_parser.py) checks exit status and compares all 1,112,064 valid Unicode scalars byte for byte with the [stock oracle](../../tests/mir/whitespace.rs). All 216 tables matched. With both paths observable, the [independent edit check](../../scripts/bench_mir_adapter.py) requires exactly one difference, at U+00A0. The count of true answers fell from 1,107,287 to 1,107,286. With the upstream source, the count stayed at 1,112,053. All 108 control digests match the unedited [T68 tables](mir-deps/raw.csv).

The [observable rows](mir-shared/raw.csv) and [control rows](mir-shared/upstream/raw.csv) include the result digest, trace counters, Cargo units, measurements and cache sizes. Both MIR modes use `--no-jit` and the same [native ABI](../MIR_RUN.md#native-dependencies). Each launch made 1,112,064 native parser calls. The caller stayed in the interpreter. The harness rejects a caller archive. No ZJIT promotion is timed here.

| State | T69 with `--recheck-transitive=stdx` | T70 adding [`--recheck-shared`](../MIR_RUN.md#rechecking-a-shared-dependency-without-cargo) |
| --- | --- | --- |
| Cold | Cargo builds the graph. The shared edge rules out direct replay of stdx edits. | Cargo builds the graph. The runner verifies the set of consumers and records the eligible commands. |
| Prepared | Reuse caller MIR and ABI adapter. | Reuse caller MIR and ABI adapter. |
| Edit | Cargo schedules stdx, bridge, parser and the caller. The adapter is rebuilt. | rustc builds stdx, bridge and parser privately, checks the caller and builds the adapter. |
| After edit | Reuse updated MIR and adapter. | Verify all three private pairs and reuse updated MIR and adapter. |

All 18 T70 edits reported `cargo_runs=0 dep_analyses=3 root_analyses=1 rechecked=1 mir_hit=0` and an adapter miss. Each added three `.zmd` archive and metadata pairs, one `.zmc` MIR entry and one `.zma` adapter. The harness removes any old Cargo timing report before every invocation. T69 produced a new report on every edit and T70 produced none. All 36 unchanged T70 launches had zero child RSS, zero compiler work and both cache hits.

The [process tests](../../scripts/test_mir.py) independently observe commands and check the contents of the Cargo target. A second graph has two intermediate libraries and no direct parser edge to the edited library. A constant folded through each branch and the MIR caller, together with a non-inlined native call, exposes stale metadata or code. The tests also cover errors in each consumer, preserved timestamps, subsequent edits, concurrent mutations, damaged or missing evidence, renamed edges and unsupported graph shapes.

## Time to first answer

The parent times from just before launching the command until it sees the first response on stderr. U+0000 has the same answer in both source states. The complete table below verifies the changed answer. Each cell shows median [minimum, maximum] in milliseconds across nine rounds. Positive paired differences favor T70. Compare modes within each series. The [observable summary](mir-shared/summary.csv) and [control summary](mir-shared/upstream/summary.csv) retain timings in nanoseconds.

### Both paths observable

| State | Stock Rust | T69 | T70 | T70 earlier than T69 | Paired T69 minus T70 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 7,193.7 [6,600.1, 15,046.6] | 7,351.0 [6,766.0, 12,844.8] | 7,969.9 [6,961.9, 15,916.1] | 3/9 | -540.9 [-6,457.1, 354.3] |
| Prepared | 623.4 [576.5, 3,024.6] | 284.5 [247.3, 2,107.0] | 284.4 [260.6, 1,389.0] | 5/9 | 18.2 [-45.1, 797.2] |
| Edit | 1,867.7 [1,621.2, 4,984.7] | 2,208.5 [1,987.9, 7,905.5] | 1,666.9 [1,412.6, 4,546.1] | 9/9 | 592.8 [465.5, 3,359.5] |
| After edit | 659.7 [588.3, 1,387.7] | 280.2 [240.2, 668.6] | 308.2 [261.5, 1,130.9] | 3/9 | -21.3 [-572.3, 126.8] |

### Upstream parser source

| State | Stock Rust | T69 | T70 | T70 earlier than T69 | Paired T69 minus T70 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 9,076.2 [6,246.6, 12,096.2] | 7,614.9 [6,658.8, 15,517.7] | 7,772.3 [6,559.1, 17,065.9] | 4/9 | -476.1 [-2,544.4, 5,367.4] |
| Prepared | 1,264.9 [533.4, 3,498.9] | 551.5 [231.3, 1,267.6] | 563.2 [247.1, 1,699.6] | 2/9 | -20.3 [-432.0, 40.9] |
| Edit | 2,061.5 [1,598.7, 4,711.8] | 2,483.3 [1,916.5, 5,625.5] | 2,098.8 [1,333.9, 4,450.3] | 8/9 | 582.6 [-1,967.0, 2,967.0] |
| After edit | 736.7 [571.8, 1,871.8] | 310.9 [234.7, 991.3] | 304.0 [243.8, 1,065.2] | 5/9 | 9.5 [-190.8, 257.6] |

## Time through process exit

This includes writing all answers. The parent reads and checks the table after the child exits.

### Both paths observable

| State | Stock Rust | T69 | T70 | T70 earlier than T69 | Paired T69 minus T70 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 7,217.6 [6,624.4, 15,074.6] | 7,405.6 [6,819.2, 12,914.0] | 8,032.2 [7,015.1, 15,974.4] | 3/9 | -540.4 [-6,450.5, 355.6] |
| Prepared | 647.9 [600.7, 3,054.6] | 338.8 [300.8, 2,171.8] | 340.4 [314.0, 1,449.1] | 5/9 | 18.9 [-45.3, 793.6] |
| Edit | 1,893.3 [1,646.6, 5,010.4] | 2,262.4 [2,041.9, 7,965.8] | 1,720.9 [1,467.3, 4,610.1] | 9/9 | 593.8 [465.3, 3,355.7] |
| After edit | 685.2 [613.3, 1,420.9] | 336.7 [294.8, 728.0] | 367.0 [314.9, 1,190.9] | 3/9 | -20.0 [-571.2, 121.0] |

### Upstream parser source

| State | Stock Rust | T69 | T70 | T70 earlier than T69 | Paired T69 minus T70 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 9,094.7 [6,261.7, 12,114.5] | 7,659.5 [6,703.2, 15,569.3] | 7,822.5 [6,604.8, 17,119.5] | 4/9 | -476.7 [-2,544.0, 5,385.9] |
| Prepared | 1,283.0 [548.7, 3,517.3] | 604.5 [277.5, 1,321.6] | 615.3 [292.9, 1,760.3] | 2/9 | -19.9 [-438.7, 34.3] |
| Edit | 2,078.6 [1,614.4, 4,733.0] | 2,533.1 [1,960.8, 5,680.2] | 2,150.2 [1,380.3, 4,500.9] | 8/9 | 580.4 [-1,967.8, 2,970.4] |
| After edit | 753.3 [587.1, 1,890.1] | 355.4 [278.4, 1,047.6] | 354.9 [289.6, 1,115.7] | 5/9 | 9.9 [-193.6, 256.5] |

## Stage timings and space

Only the first row covers cold builds. All other rows refer to the edit. The [runner](../../src/mir_main.zig) reports cumulative elapsed time through MIR receipt and the first interpreter step. Stages overlap. A dash marks an unavailable or inapplicable metric. The parser interval subtracts `transitive_recheck_ns` and `consumer_recheck_ns` from `dep_recheck_ns` in each row. Direct compilation includes preparing private inputs and validating outputs. Binding includes compiling and linking the adapter. [Publication](../../src/mir/warm.zig) includes final checks, deferred adapter publication, writing private pairs and replacing the warm index. The MIR write is timed separately. Memory peaks are independent. Cache sizes include previous entries.

### Both paths observable

| Stage | Unit | Stock Rust | T69 | T70 |
| --- | --- | ---: | ---: | ---: |
| Cold dependency work | ms | 6,430.0 [5,900.0, 13,060.0] | 6,350.0 [5,850.0, 9,830.0] | 6,850.0 [5,990.0, 12,410.0] |
| Cargo build | ms | 1,465.8 [1,257.1, 3,537.6] | — | — |
| Oracle compile and link | ms | 219.1 [182.8, 1,149.3] | — | — |
| Run the linked oracle | ms | 214.2 [206.0, 438.3] | — | — |
| Dependency work through Cargo | ms | 1,090.0 [960.0, 2,220.0] | 1,100.0 [980.0, 2,470.0] | — |
| Cargo stdx unit | ms | 490.0 [430.0, 890.0] | 460.0 [430.0, 890.0] | — |
| Cargo bridge unit | ms | 60.0 [50.0, 350.0] | 60.0 [50.0, 400.0] | — |
| Cargo parser unit | ms | 530.0 [480.0, 1,110.0] | 560.0 [490.0, 1,160.0] | — |
| Caller unit through Cargo | ms | 60.0 [50.0, 270.0] | 100.0 [90.0, 290.0] | — |
| Through MIR envelope | ms | — | 1,648.0 [1,509.3, 5,082.1] | 1,092.7 [913.7, 3,202.4] |
| Warm checks | ms | — | 111.0 [87.4, 908.4] | 145.5 [123.7, 1,079.5] |
| All three dependencies directly | ms | — | 0.0 [0.0, 0.0] | 845.1 [679.6, 1,802.2] |
| Direct stdx compilation | ms | — | 0.0 [0.0, 0.0] | 322.0 [280.3, 869.7] |
| Direct bridge compilation | ms | — | 0.0 [0.0, 0.0] | 77.4 [68.9, 269.9] |
| Direct parser compilation | ms | — | — | 405.9 [326.9, 868.1] |
| Direct caller analysis | ms | — | 0.0 [0.0, 0.0] | 108.0 [92.0, 335.0] |
| MIR export within root analysis | ms | — | 4.1 [3.4, 5.2] | 4.4 [3.5, 5.4] |
| Decode and validate | ms | — | 0.545 [0.405, 5.934] | 0.047 [0.040, 0.067] |
| Native binding | ms | — | 378.6 [344.1, 1,064.6] | 393.9 [358.1, 920.7] |
| Adapter build within binding | ms | — | 132.1 [110.1, 585.3] | 122.5 [115.8, 369.3] |
| Write MIR | ms | — | 0.503 [0.364, 5.884] | 0.306 [0.234, 0.550] |
| Verify and publish index and artifacts | ms | — | 131.1 [111.1, 1,740.3] | 155.7 [129.0, 638.2] |
| First VM step | ms | — | 2,203.7 [1,983.5, 7,887.7] | 1,659.5 [1,407.6, 4,521.4] |
| After first answer | ms | — | 54.1 [52.9, 62.2] | 54.2 [53.3, 62.5] |
| Runner peak | MiB | — | 6.984 [6.984, 7.016] | 11.609 [11.594, 11.609] |
| Child peak | MiB | — | 175.203 [175.016, 175.438] | 188.266 [186.953, 191.188] |
| Private dependency pairs | MiB | — | 0.000 [0.000, 0.000] | 4.154 [4.154, 4.154] |
| Total adapter cache | MiB | — | 0.848 [0.848, 0.848] | 0.848 [0.848, 0.848] |
| Total MIR cache excluding index and dependencies | MiB | — | 0.008 [0.008, 0.008] | 0.007 [0.007, 0.007] |
| Warm index | MiB | — | 0.048 [0.048, 0.048] | 0.063 [0.063, 0.063] |

### Upstream parser source

| Stage | Unit | Stock Rust | T69 | T70 |
| --- | --- | ---: | ---: | ---: |
| Cold dependency work | ms | 7,820.0 [5,550.0, 10,500.0] | 6,560.0 [5,770.0, 11,850.0] | 6,500.0 [5,550.0, 12,330.0] |
| Cargo build | ms | 1,625.3 [1,244.1, 3,245.1] | — | — |
| Oracle compile and link | ms | 216.2 [175.2, 1,272.6] | — | — |
| Run the linked oracle | ms | 199.2 [194.8, 218.1] | — | — |
| Dependency work through Cargo | ms | 1,170.0 [920.0, 1,750.0] | 1,200.0 [910.0, 1,850.0] | — |
| Cargo stdx unit | ms | 510.0 [410.0, 730.0] | 500.0 [410.0, 840.0] | — |
| Cargo bridge unit | ms | 80.0 [50.0, 180.0] | 80.0 [50.0, 180.0] | — |
| Cargo parser unit | ms | 550.0 [460.0, 870.0] | 610.0 [450.0, 750.0] | — |
| Caller unit through Cargo | ms | 60.0 [50.0, 330.0] | 130.0 [90.0, 270.0] | — |
| Through MIR envelope | ms | — | 1,898.4 [1,463.3, 4,851.7] | 1,461.6 [846.2, 2,713.2] |
| Warm checks | ms | — | 128.2 [88.5, 1,307.8] | 212.8 [113.4, 376.4] |
| All three dependencies directly | ms | — | 0.0 [0.0, 0.0] | 1,099.3 [638.3, 1,937.8] |
| Direct stdx compilation | ms | — | 0.0 [0.0, 0.0] | 349.1 [264.8, 698.9] |
| Direct bridge compilation | ms | — | 0.0 [0.0, 0.0] | 111.9 [67.5, 307.7] |
| Direct parser compilation | ms | — | — | 560.6 [306.0, 931.2] |
| Direct caller analysis | ms | — | 0.0 [0.0, 0.0] | 132.7 [88.2, 399.0] |
| MIR export within root analysis | ms | — | 4.0 [3.2, 6.9] | 3.8 [3.3, 5.4] |
| Decode and validate | ms | — | 0.535 [0.350, 1.307] | 0.044 [0.040, 0.067] |
| Native binding | ms | — | 413.3 [328.4, 555.6] | 416.7 [356.0, 1,106.6] |
| Adapter build within binding | ms | — | 174.6 [104.5, 243.0] | 163.0 [97.2, 427.1] |
| Write MIR | ms | — | 0.493 [0.309, 1.262] | 0.337 [0.201, 1.759] |
| Verify and publish index and artifacts | ms | — | 165.5 [109.0, 491.3] | 206.0 [123.5, 616.7] |
| First VM step | ms | — | 2,477.7 [1,912.6, 5,608.4] | 2,089.3 [1,330.1, 4,437.0] |
| After first answer | ms | — | 49.0 [43.2, 56.9] | 49.8 [44.0, 54.2] |
| Runner peak | MiB | — | 6.125 [6.109, 6.141] | 10.312 [10.297, 10.328] |
| Child peak | MiB | — | 175.312 [175.125, 175.641] | 190.734 [187.438, 191.797] |
| Private dependency pairs | MiB | — | 0.000 [0.000, 0.000] | 4.139 [4.139, 4.139] |
| Total adapter cache | MiB | — | 0.036 [0.036, 0.036] | 0.036 [0.036, 0.036] |
| Total MIR cache excluding index and dependencies | MiB | — | 0.008 [0.008, 0.008] | 0.007 [0.007, 0.007] |
| Warm index | MiB | — | 0.048 [0.048, 0.048] | 0.063 [0.063, 0.063] |

With both paths observable, the median time through receipt of MIR fell from 1,648.0 to 1,092.7 ms. T70 spent 845.1 ms on direct dependency compilation and 108.0 ms on the caller at their respective medians. The individual medians for stdx, bridge and parser were 322.0, 77.4 and 405.9 ms. Binding still took 393.9 ms, including 122.5 ms to build the adapter. This comparison changes how rustc runs as well as removing Cargo scheduling. It cannot isolate Cargo's own CPU time.

The three private pairs used 4.154 MiB. Median runner peak RSS rose from 6.984 to 11.609 MiB and median child peak from 175.203 to 188.266 MiB. The next unchanged launch still checks the private generation. Median total time for that launch rose from 336.7 to 367.0 ms. A cold launch still requires Cargo. Its dependency span alone took 6,850.0 ms at the T70 median.

With the upstream parser source, median time through MIR receipt fell from 1,898.4 to 1,461.6 ms. Direct dependency compilation took 1,099.3 ms, caller analysis took 132.7 ms and native binding took 416.7 ms at the median. The private pairs used 4.139 MiB. The next unchanged launch took 354.9 ms at the T70 median and 355.4 ms with T69.

## Host and reproduction

The [observable run](mir-shared/host.json) and [control](mir-shared/upstream/host.json) record the target, flags and hashes of the runner, shim, build manifest and fixtures. The host was an Apple M3 Max on macOS 27.0.1 with Zig 0.17.1, nightly-2026-11-24 and the pinned [ZJIT](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2). The toolchain, runner, shim and downloaded dependencies were prepared before timing.

The [benchmark loop](../../scripts/bench_mir_parser.py) rotates the order of modes. Every round starts with empty targets and caches, separate for each mode. The prepared launch retains all cold artifacts. The edit is applied in place and the fourth launch repeats it. Before each non-cold group the harness touches the caller to force stock Cargo to check it again. Stock time includes Cargo, compiling and linking the oracle, and running it. The stage table isolates the linked oracle's runtime. All modes use one Cargo job, incremental compilation off and the same caller settings for optimization level zero, debug assertions, wrapping overflow, panic abort and disabled MIR inlining. Both runner modes use Cargo content fingerprints.

The [CPU sampler](../../scripts/bench_mir.py) records idle CPU in the preceding second and during each group of three modes, including the workload. The harness waits up to two seconds before each group. The `accepted` field indicates correctness. All groups are included.

| Parser source | Idle before, % | Idle during, % | At least 75% before and 70% during |
| --- | ---: | ---: | ---: |
| Both paths observable | 28.41 [0.00, 73.10] | 22.77 [0.00, 62.94] | 0/36 |
| Upstream | 7.66 [0.00, 37.00] | 3.68 [0.00, 29.92] | 0/36 |

Neither series reached the requested seven quiet repetitions. The machine was sometimes saturated. The paired differences for the control ranged from T70 finishing 1,967.8 ms later to 2,970.4 ms earlier. The measurements establish the observed work and results on this machine. They cannot establish the size of a speedup under low contention.

Use a [clean pinned checkout](../MIR_RUN.md#cargo-library-mode) with its locked dependencies fetched. Set `RA` to the absolute path and choose a new output directory.

```sh
mise install
mise run test-mir
CARGO_BUILD_JOBS=1 mise run test-mir-shared -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run test-mir-shared -- --source "$RA" --upstream-parser
CARGO_BUILD_JOBS=1 mise run bench-mir-shared -- --source "$RA" --rounds 9 --idle-wait 2 --out target/mir-shared
CARGO_BUILD_JOBS=1 mise run bench-mir-shared -- --source "$RA" --rounds 9 --idle-wait 2 --upstream-parser --out target/mir-shared/upstream
```
