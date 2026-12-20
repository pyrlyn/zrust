---
title: Rechecking a native parser dependency without Cargo
tags:
  - zrust
  - research
---

# Rechecking a native parser dependency without Cargo

After an edit to rust-analyzer's parser, T68 ran rustc for the dependency and the caller without Cargo in **9 of 9 rounds**. T68 finished the edited table before T67 in every pair. Median completion time was 1,163.9 ms with T68, 1,601.9 ms with T67 and 1,270.4 ms with stock Rust. Cold starts and unchanged launches had higher medians with T68 than with T67. The [machine was busy](#host-and-reproduction). This experiment covers a parser call from an interpreted library. It does not launch the language server.

## Workload and correctness

The [measured code](https://github.com/pyrlyn/zrust/commit/d57570cbb2187e3e9b869f7f33d74f205bc41d39) runs the [T68 differential](../../scripts/bench_mir_deps.py) on a private archive of rust-analyzer [ab4c80c](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). The [harness](../../scripts/bench_mir_native.py) adds a small [workspace caller](../../tests/mir/keep.rs) that negates the real [parser::is_rust_whitespace](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) result. The [edit](../../scripts/bench_mir_adapter.py) adds U+00A0 to the body of the parser's [is_whitespace](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295) helper. The caller's source bytes do not change.

Each launch evaluates all 1,112,064 Unicode scalars. Both MIR runners interpret the caller, cross the checked ABI boundary for every parser call and resume MIR after return. Both use `--no-jit` to isolate the dependency path. The native library is compiled by rustc. ZJIT promotion is outside this comparison.

The [parent process](../../scripts/bench_mir_parser.py) compares each full table with the [stock oracle](../../tests/mir/whitespace.rs). The stock table itself must change at exactly one offset. Before the edit 1,112,053 entries were true. After the edit 1,112,052 were true. All 108 tables matched the corresponding source state in the [T67 data](mir-recheck/raw.csv). See the [raw measurements](mir-deps/raw.csv) for digests, process peaks, byte counts and stage counters.

## Evidence for the restart path

Each row describes nine rounds. Both runners use `--warm --recheck` and separate private caches. T68 adds [`--recheck-deps`](../MIR_RUN.md#rechecking-a-dependency-without-cargo) at initial build and on every restart.

| State | T67 | T68 |
| --- | --- | --- |
| Cold | Cargo builds the graph and the runner builds an adapter. | Same work plus recording the parser command. |
| Prepared | No child processes. | No child processes. |
| Edit | Cargo schedules the parser and caller. The runner builds a new adapter. | No Cargo units. rustc rebuilds the parser, checks the caller and builds a new adapter. |
| After edit | Reuse the new checked entries. | Reuse the new checked entries including the private archive and metadata. |

The [harness](../../scripts/bench_mir_parser.py) removes the old Cargo timing report before each launch and checks whether Cargo produces another. All nine T68 edits reported `cargo_runs=0 dep_analyses=1 rechecked=1 root_analyses=1 mir_hit=0` with nonzero compiler time and child RSS. Each produced a second caller MIR entry, a second ABI adapter and one private dependency pair. All 18 unchanged T68 repeats had zero child RSS, zero Cargo units, zero root analyses and adapter hits. No MIR launch produced a caller archive.

The [cache checks](../../scripts/bench_mir_cache.py) enforce path counters and private entry counts. The [runner tests](../../scripts/test_mir.py) also observe executable invocations and Cargo target files. One test folds the same dependency constant into the caller MIR and uses it in the native predicate. Either stale half would make the new result fail. Other tests cover repeated edits with restored mtimes, a later caller edit, type and borrow errors, incompatible signatures, missing native references, new environment reads, a corrupt private pair, configuration and transitive changes, and races during compilation. The [implementation](../../src/mir/dependency.zig) supports one direct workspace dependency under the existing parser contract. Other dependency graphs can require Cargo.

## Elapsed time

Each timing is the median [minimum, maximum] in milliseconds across nine rounds. Paired differences subtract T68 from T67 in the same round. Positive values favor T68. The [metric summary](mir-deps/summary.csv) also includes the original nanosecond values.

### First answer

The clock starts before invoking the command. The parent observes the completed U+0000 predicate on stderr. This first input has the same answer before and after the edit.

| State | Stock Rust | T67 | T68 | T68 earlier than T67 | Paired T67 minus T68 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 7,471.5 [6,429.5, 13,859.8] | 7,513.9 [6,573.4, 9,037.3] | 9,130.4 [6,851.1, 12,750.4] | 1/9 | -1,416.3 [-3,713.0, 770.9] |
| Prepared | 637.4 [557.9, 1,949.9] | 235.7 [215.6, 1,704.7] | 264.8 [232.8, 580.2] | 2/9 | -44.9 [-77.8, 1,124.5] |
| Edit | 1,251.8 [1,129.3, 4,624.6] | 1,553.2 [1,423.7, 7,776.8] | 1,109.8 [896.6, 4,100.9] | 9/9 | 571.1 [381.4, 3,675.9] |
| After edit | 716.5 [555.7, 1,324.2] | 288.6 [212.0, 2,377.2] | 306.0 [239.6, 847.0] | 3/9 | -22.5 [-201.9, 1,530.2] |

### Complete table

This interval runs through process exit, including writing the table with the changed U+00A0 byte.

| State | Stock Rust | T67 | T68 | T68 earlier than T67 | Paired T67 minus T68 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold | 7,486.7 [6,444.9, 13,877.5] | 7,568.0 [6,620.0, 9,093.8] | 9,185.4 [6,895.5, 12,806.2] | 1/9 | -1,418.9 [-3,712.4, 770.9] |
| Prepared | 653.6 [573.3, 1,968.3] | 286.6 [259.8, 1,758.7] | 308.9 [281.3, 633.3] | 2/9 | -43.8 [-81.1, 1,125.5] |
| Edit | 1,270.4 [1,146.1, 4,644.5] | 1,601.9 [1,468.3, 7,831.0] | 1,163.9 [941.7, 4,157.3] | 9/9 | 570.2 [369.7, 3,673.6] |
| After edit | 736.2 [572.4, 1,345.5] | 344.2 [256.6, 2,430.8] | 352.9 [285.7, 903.2] | 3/9 | -22.3 [-200.1, 1,527.6] |

## Where time and space went

| Stage | Unit | Stock Rust | T67 | T68 |
| --- | --- | ---: | ---: | ---: |
| Cold dependency work | ms | 6,680.0 [5,760.0, 11,790.0] | 6,310.0 [5,670.0, 7,780.0] | 7,490.0 [5,730.0, 10,510.0] |
| Cargo build | ms | 869.8 [764.6, 3,213.3] | — | — |
| Oracle compile and link | ms | 195.3 [181.1, 1,171.6] | — | — |
| Run the linked oracle | ms | 202.3 [193.0, 259.6] | — | — |
| Dependency work through Cargo | ms | 530.0 [470.0, 790.0] | 530.0 [480.0, 950.0] | — |
| Caller unit through Cargo | ms | 60.0 [50.0, 280.0] | 110.0 [90.0, 350.0] | — |
| Through MIR envelope | ms | — | 1,103.8 [990.3, 5,183.1] | 496.8 [426.5, 2,028.3] |
| Warm checks | ms | — | 107.2 [86.2, 1,250.7] | 122.6 [100.1, 1,225.7] |
| Direct parser compilation | ms | — | — | 316.4 [271.2, 621.6] |
| Direct caller analysis | ms | — | 0.0 [0.0, 0.0] | 57.7 [49.0, 183.1] |
| MIR export within root analysis | ms | — | 3.7 [3.2, 6.9] | 3.8 [3.4, 4.5] |
| Decode and validate | ms | — | 0.668 [0.361, 1.479] | 0.047 [0.041, 0.057] |
| Native binding | ms | — | 378.0 [328.5, 1,445.1] | 380.0 [334.3, 1,200.5] |
| Adapter build within binding | ms | — | 138.9 [102.3, 862.8] | 135.1 [105.0, 518.2] |
| Write MIR | ms | — | 0.622 [0.315, 1.429] | 0.333 [0.271, 1.038] |
| Verify and publish index and artifacts | ms | — | 103.9 [87.0, 1,109.3] | 181.1 [104.5, 856.8] |
| First VM step | ms | — | 1,548.5 [1,418.6, 7,739.0] | 1,104.8 [891.6, 4,086.9] |
| After first answer | ms | — | 46.2 [43.6, 56.0] | 53.3 [43.1, 59.3] |
| Runner peak | MiB | — | 5.984 [5.969, 6.000] | 8.000 [7.969, 8.016] |
| Child peak | MiB | — | 175.422 [175.156, 175.594] | 190.125 [188.219, 191.125] |
| Private dependency entry | MiB | — | — | 2.068 [2.068, 2.068] |
| Total adapter cache | MiB | — | 0.036 [0.036, 0.036] | 0.036 [0.036, 0.036] |
| Total MIR cache excluding index and dependency | MiB | — | 0.008 [0.008, 0.008] | 0.007 [0.007, 0.007] |
| Warm index | MiB | — | 0.032 [0.032, 0.032] | 0.045 [0.045, 0.045] |

Only the first row covers cold launches. All other rows cover the edit. Timings overlap. The two direct intervals include private directory work and dep-info checks. The [frontend event](../../src/mir_main.zig) includes initial evidence checks and receipt of the new MIR. Native binding includes compiling and linking the adapter on a miss. On T68 the [final verification](../../src/mir/warm.zig) also includes deferred adapter publication and the dependency write. The MIR write is timed separately. The first VM step is cumulative from runner startup. A dash denotes a metric that does not apply. RSS values are separate high-water marks. Cache sizes include older entries.

The largest difference on the edit path was time through receipt of the caller MIR. Its median went from 1,103.8 to 496.8 ms. Direct parser compilation accounted for 316.4 ms and caller analysis for 57.7 ms at their respective medians. This change removes Cargo orchestration and also changes how rustc runs. The data do not isolate Cargo's own CPU time. Binding still took about 380 ms in both modes. Final checks and publication took longer with T68, which also retained a 2.068 MiB dependency pair per edited generation.

Cold runs still build all dependencies through Cargo. Their measured span alone reached 7,490 ms at the T68 median. Repeats still check the parser evidence, and after the edit they also read and verify the private pair. The higher medians in these cases and the wide ranges argue against assuming a benefit for other restart patterns.

## Host and reproduction

The [host record](mir-deps/host.json) gives compiler revisions, flags, the rust-analyzer revision and SHA-256 hashes of the runner, shim, fixtures and package manifest. The benchmark used Apple M3 Max, macOS 27.0.1, Zig 0.17.1 and nightly-2026-11-24. The runner includes the [pinned ZJIT](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2). The runner, shim, toolchain and downloaded dependencies were ready before timing.

The [benchmark loop](../../scripts/bench_mir_parser.py) rotates mode order across rounds and isolates each mode's target and caches. Each round starts empty. Prepared retains the initial build. The edit runs in place. After edit repeats that version. The harness touches the caller before each non-cold group so stock Cargo checks it again. Stock includes compiling the library, compiling and linking the oracle and running it. A separate row times the linked oracle alone. All modes use one Cargo job, no incremental compilation, debug assertions, optimization level zero, wrapping overflow, abort on panic and disabled MIR inlining in the caller. Both MIR modes use Cargo content fingerprints on the Cargo path.

The [CPU sampler](../../scripts/bench_mir.py) recorded a median of 28.09% idle [0.00%, 79.43%] before each group and 25.11% [0.01%, 65.71%] during the group, including the workload. **0 of 36 groups** reached both 75% before and 70% during execution. Every measured group is included. The `accepted` column records correctness. Timing comparisons describe this host under load. A quiet-host estimate is still missing.

Prepare a [clean pinned checkout](../MIR_RUN.md#cargo-library-mode) and set `RA` to its absolute path. Use a new output directory. The differential test runs the four states once.

```sh
mise install
mise run test-mir
CARGO_BUILD_JOBS=1 mise run test-mir-deps -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run bench-mir-deps -- --source "$RA" --rounds 9 --idle-wait 2 --out target/mir-deps
```
