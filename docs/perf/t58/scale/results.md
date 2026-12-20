---
title: "T58. Four codegen units on wide and deep graphs"
tags:
  - zrust
  - research
---

# Four codegen units on wide and deep graphs

**Scope.** This study is specific to the code in [#130](https://github.com/pyrlyn/zrust/pull/130)
at `f803fe9172beabaa7791b3f5fea75deef3e1b685`. Its benchmark commit is
`7c2b9375b3c2525f5da436beb3d4ced6865ed7f1`. The owner
[closed the PR](https://github.com/pyrlyn/zrust/pull/130#issuecomment-7878717289) during this study.
The reuse work moved to [#117](https://github.com/pyrlyn/zrust/pull/117). Neither #117 nor
the later main at `c3f65ada4ccf2d2020e640b6ccc72c41dc6df0cb` was measured. The original baseline
remained fixed across the two graphs. The compiler, defaults and release behavior are unchanged.

**Decision.** Keep compact off. It reduced cold total in all 12 comparisons with ordinary reuse
and cut wide leaf API cost. Editing the large dependent locally was slower in 21 of 24 comparisons
with ordinary reuse and in 23 of 24 comparisons with main. The narrower layout can force a small
edit to regenerate an object 16 to 29 times as large. No merge recommendation.

## Experiment

- **A, main** uses `caa205cc86942d87a6fd0f23d77e49ce931b2b69`.
- **B, reuse** uses the #130 compiler from `1bc2e6ba0b9920c16a1ed764b2af176907798389`
  with `ZRUST_BODY_REUSE=1`.
- **C, compact** uses the identical compiler with `ZRUST_BODY_REUSE=1 ZRUST_REUSE_COMPACT=1`.
  The four-unit setting applies to eligible dependent libraries when they compile. The leaf
  and executable keep the original layout. B versus C isolates the layout choice. A versus C
  includes all changes from [the previous prototype](../recheck/results.md).

The [benchmark](../../../../scripts/bench_layout.py)
extends the [growth fixture](../../growth.md) and reuses the body benchmark's native configuration,
live logging, prepared sets and archive checks. Both graphs contain 200 libraries plus the app.
In the wide graph, 50 leaves feed 150 direct consumers of c0. In the deep graph, each library
above c0 depends on its predecessor. The app calls every library, including c199.

| Location | Purpose |
|---|---|
| c0 | The edited leaf. Only a direct consumer with proofs for all inputs can skip rustc. |
| c100 | A normal dependent with 60 generated public functions plus its entry point. The chain continues through c199 on the deep graph. |
| c199 | A large dependent with 32 additional inline modules, each containing another 60 generated functions and a separate entry point. All 33 entry points contribute to stdout. |

The c199 body edit changes a literal in the last module. The API edit changes an exported constant
used by the outer entry point. Edits to c0 and c100 also use a private function and an exported
constant. The private function affects callers of `f0` and `f1`. The constant affects the library's
own `run` result. Each edit changes only a four-digit value. The files retain their lengths and
line positions. Single-file modules keep the source proof eligible. This is a synthetic workload
with many independent functions. It does not model every real large crate.

## Protocol

On the same 16-core M3 Max, macOS 27.0.1 arm64, Zig 0.17.1 and nightly-2026-11-24, run one
locked offline strict debug build at a time with 16 Cargo jobs and incremental compilation enabled.
Each arm has its own installation, Cargo home, source tree, target and set. Every cold build
recreates the workspace with no target, installed set or cached objects. No-op follows the final
cold build. Edit groups then run in place in the order c199, c100, c0, body before API.
The two prepared groups install a set from the original unedited workspace into a new checkout
for every sample. Preparation itself is outside the comparison. Tracing is off.

For each scenario run six accepted triples, in order ABC, CBA, BCA, ACB, CAB, BAC. Each arm
occupies each position twice. A rejected triple repeats the same order with a fresh literal.
The in-place workspace retains the preceding edit even after rejection. All three arms advance
together. An independent calculation checks stdout on all four launches after each build.
Build time excludes writing the source. Total adds the first launch through successful exit.
The other launches, inode walks and archive checks are outside that total.

The [same observer](https://github.com/pyrlyn/zrust/blob/4249d2b94af712b92d4452e33ad2faccab4d2029/scripts/bench_quiet.py)
as in the previous study gates the entire triple. One core is 100%. Wait for five consecutive
samples below 350% outside CPU, 90% for the largest non-file-service process and 10% for
recognized outside compilers. Exclude the benchmark process tree. Reject all three arms at
10% outside compiler use or on two successive samples above 400% outside CPU or 100% for one
process. File notifications and on-access scanning count in the preflight total and are recorded
separately during builds. Their cost stays in the timings. Process-name matching and roughly
one-second sampling can miss short jobs. Keep every attempt and select on load alone.

For in-place edits, compare the edited library's `.rcgu.o` files before and after Cargo by
device, inode and modification time. This estimates the logical size of the replaced objects.
It does not measure physical device writes. Target sizes count each inode once. Verify the
archive's embedded crate hash against its `.rmeta` for c0, c100 and c199 after every build.
The live shim log verifies exactly which compilers ran and which codegen units were reused.
Cargo can replay diagnostics of fresh crates, so only the cold rows give live process counts
from backend audit lines alone.

The wide study retained 60 of 89 attempts. Across 520 accepted samples the median external CPU
excluding file services was 192.35% across 16 cores. Recognized compiler use peaked at 8.7%
and file services at 592.2%. The deep study retained 60 of 76 attempts. Across 1,912 accepted
samples these values were 221.7%, 0% and 410%. Background activity remains visible. These are
windows without detected sustained competing compute under the specified rule.

On wide c0 API attempt 11 the host stalled for minutes and the observer lost samples. The raw times
are preserved and the whole triple is marked `monitor gap`. There are no usable CPU rows for that
attempt. The run resumed after checking the accumulated edits against all three source trees and
keeping the two accepted orders. The repeat started with the same BCA permutation. Subsequent
preflights also waited for the one-minute load average to fall to 22 or below and process sampling
to take at most 0.5 s. Disk-space waits took place between attempts. The baseline installation
was cleared from its original cache during the study. The deep run used the copies retained by
the wide experiment. The SHA-256 of every tool matched the [earlier installation](../recheck/compact/tools.sha256).

## Wide graph

All times are seconds. The three arm columns show medians of total time. The differences are
medians of the six paired differences, each computed within one triple. Negative means faster
with compact. The last column counts lower compact totals against main and ordinary reuse
respectively. Each graph's ranges file includes the separate build and launch measurements.

| Edit | Main | Reuse | Compact | C − A | C − B [min, max] | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 6.877 | 7.025 | 6.611 | -0.228 | -0.471 [-0.572, -0.077] | 5/6 · 6/6 |
| No change | 0.270 | 0.278 | 0.271 | -0.003 | -0.003 [-0.132, +0.018] | 4/6 · 3/6 |
| c199 body | 1.076 | 1.111 | 1.229 | +0.193 | +0.120 [-0.150, +0.247] | 1/6 · 1/6 |
| c199 API | 1.036 | 1.091 | 1.223 | +0.194 | +0.117 [-0.025, +0.174] | 0/6 · 1/6 |
| c100 body | 0.584 | 0.588 | 0.564 | -0.023 | -0.023 [-0.039, +0.006] | 4/6 · 5/6 |
| c100 API | 0.568 | 0.589 | 0.572 | +0.001 | -0.020 [-0.038, +0.009] | 1/6 · 5/6 |
| c0 body | 2.943 | 1.002 | 0.890 | -2.053 | -0.088 [-0.199, -0.014] | 6/6 · 6/6 |
| c0 API | 3.063 | 3.506 | 2.481 | -0.603 | -0.849 [-1.409, -0.457] | 6/6 · 6/6 |
| Prepared c199 body | 2.198 | 2.305 | 2.314 | +0.123 | +0.008 [-0.086, +0.059] | 1/6 · 3/6 |
| Prepared c0 body | 5.845 | 1.447 | 1.297 | -4.555 | -0.112 [-0.523, -0.008] | 6/6 · 6/6 |

[Raw triples](wide/trials.csv), [paired deltas](wide/summary.csv), [ranges](wide/ranges.csv),
[decisions](wide/decisions.csv), [CPU](wide/load.csv), [sets](wide/prepared.csv),
[checksums](wide/tools.sha256), [imports](wide/artifacts.txt).

A c0 body edit ran 152 compilers in main and two in both reuse arms. The 150 validated hits also
worked with prepared dependencies. On a c0 API change all 152 recompiled. Compact still improved
the total over ordinary reuse by a median 849 ms. For c100 or c199 edits only the edited library
and app compiled in every arm. The c100 differences were small. For c199 the compact build
alone took a median 125 ms longer for a body edit and 126 ms longer for API than ordinary reuse,
using within-triple differences.

## Deep graph

| Edit | Main | Reuse | Compact | C − A | C − B [min, max] | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 22.839 | 22.744 | 22.237 | -0.689 | -0.535 [-0.892, -0.065] | 6/6 · 6/6 |
| No change | 0.288 | 0.293 | 0.285 | -0.001 | -0.009 [-0.045, +0.006] | 3/6 · 5/6 |
| c199 body | 1.175 | 1.180 | 1.284 | +0.116 | +0.098 [-0.048, +0.154] | 0/6 · 1/6 |
| c199 API | 1.184 | 1.197 | 1.340 | +0.143 | +0.131 [+0.122, +0.167] | 0/6 · 0/6 |
| c100 body | 9.805 | 9.851 | 9.391 | -0.172 | -0.656 [-1.349, +0.325] | 4/6 · 4/6 |
| c100 API | 9.948 | 9.698 | 9.547 | -0.340 | -0.579 [-1.020, +0.214] | 5/6 · 5/6 |
| c0 body | 18.259 | 17.663 | 16.661 | -0.774 | -1.803 [-2.764, +1.976] | 5/6 · 4/6 |
| c0 API | 18.384 | 18.209 | 17.851 | -0.628 | -0.766 [-3.019, +0.822] | 5/6 · 4/6 |
| Prepared c199 body | 2.187 | 2.116 | 2.093 | -0.074 | -0.006 [-0.055, +0.008] | 5/6 · 3/6 |
| Prepared c0 body | 21.997 | 22.009 | 21.292 | -0.692 | -0.717 [-0.918, -0.366] | 6/6 · 6/6 |

[Raw triples](deep/trials.csv), [paired deltas](deep/summary.csv), [ranges](deep/ranges.csv),
[decisions](deep/decisions.csv), [CPU](deep/load.csv), [sets](deep/prepared.csv),
[checksums](deep/tools.sha256), [imports](deep/artifacts.txt).

Only c1 can reuse a proof after a c0 body edit. Counts were 201 → 200 → 200, including when
starting with a prepared set. A c0 API change ran all 201. Both c100 edits ran 101 compilers,
and both c199 edits ran two. The c0 and c100 in-place differences span both signs. These
observations give little support for predicting a general deep rebuild improvement. The loss
for c199 is clearer. For its API edit the compact total exceeded ordinary reuse by 122 to 167 ms
in all six runs. Compared to main it was higher in all six for both edit kinds.

## Why the position and size matter

The large dependent went from 85 ordinary units to four. Exactly one unit was rebuilt in every
in-place edit to that library. Its replacement object had the following size in bytes.

| Graph and edit | Main | Reuse | Compact | Compact / reuse |
|---|---:|---:|---:|---:|
| Wide c199 body | 196,392 | 196,392 | 5,713,784 | 29.1× |
| Wide c199 API | 196,936 | 196,928 | 5,713,784 | 29.0× |
| Deep c199 body | 196,376 | 196,376 | 3,131,144 | 15.9× |
| Deep c199 API | 196,840 | 196,840 | 5,710,160 | 29.0× |

The ordinary c100 library went from 21 units to four. Its body edit replaced about 194 KB in all
arms. The observed cost of grouping independent functions depends on the work in the changed
unit. These data cannot identify a safe source-size cutoff. On a prepared c199 body edit all
85 or four units of c199 had to be produced. Both graphs split three to three between B and C.
The cost of the in-place partial rebuild does not transfer directly to this scenario.

| Bytes | Main | Reuse | Compact |
|---|---:|---:|---:|
| Wide cold target, median rounded | 930,156,617 | 930,417,650 | 918,211,274 |
| Wide prepared set | 199,716,999 | 200,048,077 | 193,948,344 |
| Deep cold target, median rounded | 941,449,631 | 941,423,490 | 925,520,788 |
| Deep prepared set | 190,911,858 | 190,933,699 | 182,975,559 |

## Checks and reproduction

Every cold row required 201 successful native invocations. Wide native units were 6,421 / 6,421 /
3,807 and deep units were 4,314 / 4,314 / 867. No cold row reused units. Object-cache and all
five LLVM counters were zero. `otool -L` and `nm -u` found no LLVM or ORC imports in the generator,
launcher writer or runner. The isolated installations omit the LLVM provider. There is no ORC
counter. The earlier wide:50 control still went from 40 to two compilers for the body edit and
ran all 40 for the API edit. The 19 integration checks passed with each layout and all 43 benchmark
unit tests passed locally. Across the six accepted c0 body edits on each graph, the leaf had
six different crate hashes in main and one in each reuse arm. For API edits the edited library
had six different hashes in every arm at all three positions. All 120 retained triples matched
the monitor decisions. A separate check recomputed each summary metric from the raw rows
by matching the scenario and attempt identifiers.

Use a checkout of the #130 head above with this benchmark patch applied. Build main at the pinned
SHA in a separate checkout as in the [original instructions](../results.md#reproduce). Set `BASE`
to that checkout's absolute `zig-out` path. Set `OBSERVER` to the directory containing
`bench_quiet.py` from #129 at commit `4249d2b94af712b92d4452e33ad2faccab4d2029`.
Use a quiet Mac and unique output directories.

```sh
mise install
mise run build -- -Doptimize=ReleaseFast -j3
mise run test-bench-cargo
mise run test-body-reuse
mise run test-body-reuse -- --compact
mise run bench-body -- --base "$BASE" --shape wide:50 --compact --rounds 1 --out .zig-cache/control50
for graph in wide deep; do
  PYTHONPATH="$OBSERVER" mise run bench-layout -- --base "$BASE" --monitor --shape "$graph:200" --rounds 6 --modules 32 --out ".zig-cache/scale-$graph"
done
```

Filter `trials.csv` by `kept=1`. Group by scenario and arm for the ranges. Match scenario and
attempt across arms for `summary.csv`. The raw observer emits `pairs.csv` and `load.csv` per
scenario. Here each file is combined across scenarios with the scenario column added.
Observer `round` identifies the same attempt as `attempt` in the trial file. Zero object bytes
outside in-place edit rows mean the replacement measurement did not apply.
