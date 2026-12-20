---
title: "T57. Paired rust-analyzer trials with outside CPU monitoring"
tags:
  - zrust
  - research
---

# Paired rust-analyzer trials with outside CPU monitoring

## What was measured

Repeat the [two separate experiments](../results.md#ranking-and-falsification) on the same 16-core
Apple M3 Max, macOS 27.0.1 arm64, Zig 0.17.1, nightly-2026-11-24. A is main
`caa205cc86942d87a6fd0f23d77e49ce931b2b69`. B uses the implementation at
`53ce6c2ef6d6bb8ddedd6ebf899a70ab2bc3c6f5`. The monitor and benchmark are in
`4249d2b94af712b92d4452e33ad2faccab4d2029`. Each experiment enables exactly one switch.
The reference [server archive](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea)
and the [probe, settings and timing boundaries](../results.md#baseline-and-protocol) are unchanged.
The version suffix records the enclosing ZRust checkout, which advanced between attempts in the
thread experiment. The marker and suffix agree across both arms within each pair.

Each cold target starts empty, with downloaded sources only. Build ends at Cargo exit. Server time runs
from starting the built executable to a checked `documentSymbol` response for an unsaved change.
Vim verifies the server version in `initialize` and checks that the returned name is the requested
`probe_…` and its kind is Function (12). Total runs from build start through this reply, including
Vim startup. The no-op and edits reuse that arm's workspace in order. The prepared case installs
a previously built set in another fresh workspace. Its total includes installation. No tracing
runs alongside timed work. Seconds below are median [minimum, maximum]. Compute each paired
difference as B minus A before taking its median.

## Waiting for a quiet window

The [observer](https://github.com/pyrlyn/zrust/blob/b7f08e318e290ff8ce7c64c722b803b49d6ce610/scripts/bench_quiet.py) excludes the runner and its descendants and samples
outside processes about once per second. One CPU core is 100%. Start a pair only after five consecutive
observations below 350% combined, 90% for the largest non-file-service process and 10% for compilers.
Reject the whole pair when compiler CPU reaches 10% or two successive samples exceed either 400%
outside CPU or 100% for a single process. File notifications and on-access scanning count in the
preflight total. During the run they are recorded separately, as they also respond to the output files.
Their cost remains in the timings. Brief activity between samples can go undetected.

AB and BA alternate. A rejected pair repeats in the same order. No choice uses an arm's elapsed time.
Raw measurements include rejected pairs. Use `pairs.csv` to select rounds with `kept=1`.
The first series paused between attempts to allow the rebuild trials to run separately. After attempt 32
a local preflight also waited for 30 observations without an interruption and with mean outside
non-file-service CPU below 300% before resuming the normal start checks. The first monitor was
already running when the cross-worktree lock and sample gap guard were added. The maximum gap
within a retained thread pair was 1.149 s.

## Two dependency threads

Three of 27 attempts passed the load check. Accepted outside compiler use peaked at 4.5%.
Median outside CPU excluding file services was 215.4% across 16 cores. File services reached 613.6%.

| Cold only | Main | Two threads | Median B − A | Lower in B |
|---|---|---|---:|---:|
| Build | 22.199 [20.344,22.392] | 21.053 [21.017,21.719] | −0.672 | 2/3 |
| Server | 0.210 [0.207,0.323] | 0.210 [0.200,0.328] | −0.0003 | 2/3 |
| Total | 22.423 [20.568,22.784] | 21.268 [21.241,22.115] | −0.669 | 2/3 |

Total changed by +0.700, −1.182 and −0.669 s. The direction changed across pairs.
Keep `ZRUST_TRY_DEP_JOBS` off. Cold target medians counting each inode once were
2,548,031,763 → 2,547,927,491 bytes.

[Raw](jobs/answers.csv), [summary](jobs/summary.csv), [paired differences](jobs/differences.csv),
[decisions](jobs/pairs.csv), [CPU](jobs/load.csv), [imports](jobs/artifacts.txt), [tools](jobs/tools.sha256).

## Sixteen binary codegen units

Four of eleven attempts passed. Accepted compiler CPU outside the benchmark was zero in all
266 samples. Median outside CPU excluding file services was 165.4%. Individual spikes reached
246.3% and file services reached 809.1%. This filter screens for sustained competing work.
It cannot isolate the server launch from short bursts of file activity.

| Scenario | Build A → B | Server A → B | Total A [min,max] | Total B [min,max] | Median B − A total | Lower total in B |
|---|---|---|---|---|---:|---:|
| Sources | 19.756 → 19.728 | 0.278 → 0.257 | 20.192 [19.770,21.519] | 20.054 [19.051,21.364] | −0.325 | 3/4 |
| No change | 0.315 → 0.310 | 0.198 → 0.200 | 0.528 [0.514,0.555] | 0.519 [0.506,0.554] | +0.000 | 2/4 |
| Body | 2.365 → 2.138 | 0.202 → 0.203 | 2.584 [2.488,2.903] | 2.351 [2.326,2.523] | −0.234 | 4/4 |
| API | 2.990 → 2.760 | 0.195 → 0.205 | 3.197 [2.969,3.443] | 2.968 [2.928,3.116] | −0.220 | 4/4 |
| Prepared libraries and session | 2.765 → 2.567 | 0.206 → 0.195 | 2.983 [2.857,3.467] | 2.774 [2.734,2.932] | −0.216 | 4/4 |

Cold build ranged from 19.483 to 21.305 s in A and 18.739 to 21.134 s in B. The server
ranged from 0.200 to 0.378 s in A and 0.211 to 0.415 s in B. Although its marginal median
went down, the server took longer in three pairs. Its median paired difference was +26 ms
with a range of −142 to +95 ms. Cold total differences went from −719 to +221 ms.
No-op was split evenly. The three repeatable reductions here came from the builds after
edits and from a prepared set. In each, the compiler reused 116 fewer incremental units
with the smaller binary layout. Live native unit counts for those scenarios were unchanged.

The median cold target size rounded to bytes was 2,547,988,238 → 2,547,639,968.
The [prepared sets](bin/prepared.csv) contained 2,613 → 2,497 files and
972,069,350 → 971,743,628 bytes. Set creation ran once per arm outside the timed pairs.

**Decision.** Keep `ZRUST_TRY_BIN_UNITS` opt-in. The four pairs support a rebuild benefit
for this workload. The cold total effect is small compared with its spread, and startup
alone was inconsistent. Neither trial justifies changing defaults or merging. Release is unchanged.

[Raw](bin/answers.csv), [summary including all ranges](bin/summary.csv),
[paired differences](bin/differences.csv), [decisions](bin/pairs.csv),
[CPU](bin/load.csv), [imports](bin/artifacts.txt), [tools](bin/tools.sha256).

## Strict native execution and reproduction

Every cold row recorded 240 successful compiles. Native units equal all units, 6,335 in both
thread arms and 6,335 → 6,219 in the binary experiment. No cold row installed prepared artifacts
or reused units. All object cache and LLVM counters were zero across all scenarios. The isolated
installations omit the LLVM provider. `otool -L` and `nm -u` showed no LLVM or ORC imports
in the native generator, runner and launcher writer. There is no separate ORC counter.
Both experiments used the same tool hashes.

Follow the [build and archive setup](../results.md#reproduce) for `BASE`, `RA` and `HOME_RA`.
Use separate output directories and the default paired order. Only the monitor is shared with
[the rebuild study](https://github.com/pyrlyn/zrust/pull/130). The two branches build independently.

These commands need the T57 tools: `scripts/bench_answer.py`, `scripts/bench_quiet.py`, the `bench-answer` and `bench-quiet` tasks, and the trace and `ZRUST_TRY_*` switches in the driver. They were not merged into `main` (neither switch justified it), so check out commit [`b7f08e3`](https://github.com/pyrlyn/zrust/tree/b7f08e318e290ff8ce7c64c722b803b49d6ce610) (pull request #129) to run them.

```sh
mise run test-bench-cargo
mise run bench-quiet -- bench_answer --checkout "$RA" --base "$BASE" --home "$HOME_RA" --out .zig-cache/clean-jobs --experiment ZRUST_TRY_DEP_JOBS --cold-only --rounds 3
mise run bench-quiet -- bench_answer --checkout "$RA" --base "$BASE" --home "$HOME_RA" --out .zig-cache/clean-bin --experiment ZRUST_TRY_BIN_UNITS --rounds 4
```

Each invocation writes `answers.csv`, `load.csv`, `pairs.csv` and `summary.csv`. Join the retained
rows on round and scenario to subtract `current` from `jit` for each metric in `differences.csv`.
The observer waits until the requested number of pairs have passed. Leave any additional
cooldown outside the measured intervals. Use `bench-answer --trace` separately for phase analysis.
