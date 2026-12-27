---
title: "T55.2. API edits in the middle and at the top of a graph"
tags: [zrust, research]
---

# API edits in the middle and at the top of a graph

**Keep [#117](https://github.com/pyrlyn/zrust/pull/117) in draft.**
Checking dependencies while the compiler runs removes most of the wait for the launcher.
The updated driver reaches the first correct output sooner than the old driver in 22 of
24 pairs for c100 and c199 API edits. It beats main in only six of those pairs.
The paired median still favors main at each site. The strongest evidence of a remaining
regression is the prepared c0 API edit, slower than main in 12 of 12 pairs.

## Comparison

| Arm in trials | Revision | Behavior |
|---|---|---|
| A, main | `dea7ec8ed8d668c9b63c4e4ae0a757fd2486b9de` | No dependent reuse |
| B, reuse | `13ef2584c2ccab14036996fad1278e3c99cfe27c` | Previous #117, compact off |
| C, fixed | `2919b8c5f98d88558aad6d7d40367681b85d73cd` | Updated #117, compact off |

The harness revision `be18850b919d7cd1a78cbfe7f42b8d4f713f51ca` adds the
`--candidate fixed` label. This selects the driver's defaults. The name identifies
the arm, without implying parity. All three builds include the same upstream changes.
Main subsequently advanced to `69947b81f7d957a85f4f0465adf92a508224e284`
for release packaging, notices and related tests. The driver, shim, build and graph
sources are unchanged.

The first three numbers in each row are medians in seconds through the first checked
program output. Each arm ran six times. Subtract within a triple before taking the
median difference. Brackets show its full range against A. Negative favors C.
The last column counts pairs in which C finished first against each control.
The linked tables give the separate build and launch times, ranges, target sizes,
object bytes and all three pairings.

### Wide graph

| Edit | Main | Previous | Updated | C − A [min, max] | C − B | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 7.471 | 8.051 | 7.609 | +0.127 [-0.666, +1.092] | -0.469 | 3/6 · 5/6 |
| No change | 0.281 | 0.289 | 0.289 | +0.007 [-0.021, +0.032] | -0.008 | 3/6 · 4/6 |
| c199 body | 1.141 | 1.378 | 1.031 | -0.113 [-0.285, -0.080] | -0.368 | 6/6 · 6/6 |
| c199 API | 1.114 | 1.557 | 1.143 | +0.042 [-0.049, +0.121] | -0.395 | 1/6 · 6/6 |
| c100 body | 0.588 | 0.745 | 0.490 | -0.093 [-0.135, -0.087] | -0.264 | 6/6 · 6/6 |
| c100 API | 0.625 | 0.957 | 0.638 | +0.028 [-0.001, +0.583] | -0.316 | 1/6 · 5/6 |
| c0 body | 3.298 | 1.105 | 0.828 | -2.468 [-2.683, -2.101] | -0.310 | 6/6 · 6/6 |
| c0 API | 3.200 | 3.767 | 3.674 | +0.345 [-0.166, +1.036] | -0.153 | 1/6 · 4/6 |
| Prepared c199 body | 2.021 | 2.614 | 2.266 | +0.201 [-0.048, +0.277] | -0.416 | 1/6 · 6/6 |
| Prepared c0 body | 5.366 | 1.564 | 1.258 | -4.108 [-4.182, -3.679] | -0.289 | 6/6 · 6/6 |
| Prepared c0 API | 5.198 | 6.329 | 5.895 | +0.629 [+0.272, +1.098] | -0.233 | 0/6 · 5/6 |

[Raw triples](wide/trials.csv), [paired deltas](wide/summary.csv), [ranges](wide/ranges.csv),
[decisions](wide/decisions.csv), [CPU](wide/load.csv), [sets](wide/prepared.csv),
[checksums](wide/tools.sha256), [imports](wide/artifacts.txt).

### Deep graph

| Edit | Main | Previous | Updated | C − A [min, max] | C − B | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 21.808 | 22.797 | 22.247 | +0.437 [-0.444, +0.520] | -0.408 | 1/6 · 6/6 |
| No change | 0.262 | 0.277 | 0.269 | +0.010 [-0.249, +0.026] | -0.006 | 1/6 · 4/6 |
| c199 body | 1.174 | 1.363 | 1.054 | -0.105 [-0.129, -0.059] | -0.317 | 6/6 · 6/6 |
| c199 API | 1.124 | 1.514 | 1.158 | +0.045 [-0.059, +0.100] | -0.348 | 2/6 · 6/6 |
| c100 body | 9.327 | 1.783 | 1.438 | -7.906 [-8.602, -7.695] | -0.353 | 6/6 · 6/6 |
| c100 API | 9.806 | 10.786 | 10.250 | +0.597 [-0.544, +1.761] | -0.621 | 2/6 · 5/6 |
| c0 body | 16.217 | 2.879 | 2.667 | -13.699 [-15.330, -13.387] | -0.265 | 6/6 · 6/6 |
| c0 API | 18.395 | 19.379 | 18.803 | +0.747 [-2.128, +2.720] | -0.838 | 2/6 · 4/6 |
| Prepared c199 body | 2.056 | 2.569 | 2.250 | +0.170 [-0.202, +0.271] | -0.325 | 1/6 · 6/6 |
| Prepared c0 body | 22.209 | 3.165 | 2.757 | -19.306 [-19.486, -18.994] | -0.348 | 6/6 · 5/6 |
| Prepared c0 API | 22.373 | 23.225 | 22.826 | +0.629 [+0.074, +0.921] | -0.330 | 0/6 · 6/6 |

[Raw triples](deep/trials.csv), [paired deltas](deep/summary.csv), [ranges](deep/ranges.csv),
[decisions](deep/decisions.csv), [CPU](deep/load.csv), [sets](deep/prepared.csv),
[checksums](deep/tools.sha256), [imports](deep/artifacts.txt).

## What changed on a miss

The original launcher wrapper read the interfaces before compiling, then read and
hashed hundreds of inputs after rustc exited. It read the interfaces again when
saving the result. The driver now groups identical library paths by their complete
stem including the directory. Cargo supplied 400 metadata and archive arguments
for 200 libraries. The first prototype only accepted archives, so these real invocations
fell back to serial processing. Coalescing both extensions retains the stronger archive
check. The keys still cover each argument in order.

* The first 40 metadata bytes can reject a record. A match still needs the full
  proof, metadata, generic list and, for an archive input, its BLAKE3 digest.
* A launcher with at least eight different libraries can schedule up to eight workers.
  On a miss they check inputs alongside rustc. The parent keeps draining diagnostics,
  waits for completion and holds the shared producer locks until it finishes publishing.
  A failed check prevents recording. Libraries keep the serial path so the next crate
  can start on an early metadata notification. Small batches, dynamic inputs and
  insufficient descriptor limits also keep that path.
* A local source change now rejects a saved unit from authenticated dep-info before
  staging the old archive. A hit still verifies the staged bytes. A newly compiled
  library uses the same digest for each proven output and its corresponding hard link.
  The [prepared set](../reuse.md) still stores a single copy.

### Separate diagnostic runs

[Raw spans in microseconds](trace.csv) come from throwaway instrumented builds,
outside the comparison. On the wide graph, alternate a c100 and a c199 API edit
three times after a clean build. For each arm the launcher has six observations and
each edited library has three. These spans locate work under ambient load. They
do not estimate an end-to-end gain. Times below are medians in milliseconds.

| Unit | Restore B → C | Child B → C | Dependencies inside save B → C | Save B → C |
|---|---:|---:|---:|---:|
| Launcher | 27.135 → 3.991 | 156.662 → 164.548 | 246.663 → 0.382 | 279.098 → 6.300 |
| c100 | 3.388 → 0.310 | 113.737 → 127.349 | 0.438 → 0.500 | 5.925 → 5.299 |
| c199 | 18.674 → 0.948 | 596.302 → 570.926 | 0.778 → 0.742 | 38.933 → 21.591 |

To collect these spans, time entry through return of `Unit.restore`, `interfaces`,
`dependencies` and `save` with `std.Io.Clock.awake.now(u.io)` and
`start.durationTo(end).toMicroseconds()`. Time the child from before spawn through
wait. Use each arm with the same `bench_layout.Graph(("wide", 200), 32)` and
`sample` as the comparison, starting the six edits at literal 1002. Select the
edited crate and app in each log. The first interface read falls inside restore.
In B, the second falls inside save. In C, the launcher dependencies span measures
only the join and ordered reduction after the child. The workers have already
been running. Adding these spans would double count time.

A separate argument trace found four compiler probes at cold start and none on
the two API edits. Caching responses would miss this bottleneck. All three arms
on deep c100 API edits reused 2170 of 2171 regular codegen units. They still
invoked rustc 101 times. On c199 each reused 91 of 92 units with two rustc calls.
Changing the interface invalidation rule to cut that count would require new
evidence that the downstream inputs were equivalent.

## Correctness and space

| Prepared c0 body edit | Compiler calls A → B → C | Set bytes A → B → C |
|---|---:|---:|
| Wide 50 | 40 → 2 → 2 | 45,995,417 → 46,119,893 → 46,119,893 |
| Wide 200 | 152 → 2 → 2 | 199,705,982 → 200,208,693 → 200,208,692 |
| Deep 200 | 201 → 2 → 2 | 190,903,338 → 191,410,151 → 191,410,151 |

The small graph has three extra modules and one accepted triple per scenario.
Use it only for correctness. See the [small trials](check50/trials.csv),
[sets](check50/prepared.csv), [decisions](check50/decisions.csv) and
[monitor](check50/load.csv). The set omits the app, so the edited library and
the app both compile. In place, the checked launcher can also be restored.
It reads the current archives. Only the edited library compiled on each body edit.

[Installed driver checks](invalidation.txt) exercise signature, generic, inline,
constant, const function, macro, feature and compiler-wrapper changes. A new
12-library case edits c0 while changing an unrelated archive header without
changing its length or metadata. The failed digest check forces recompilation of
the app. Replacing the valid archive restores the hit. Program outputs advance
from 1000 through 1003. The tests also cover failed metadata publication, changed
generic lists and native inputs. The compiler test changes a wrapper at the same
path while retaining the pinned nightly.

The harness checks four executions against its own calculation and matches each
sampled standalone metadata hash to the archive's embedded stub. On c0 body edits
both reuse arms kept a stable crate hash. At every API site all six accepted hashes
differed. Each in-place default edit replaced one incremental object in the edited
library. Live counts come from the shim log, since Cargo replays old diagnostics.
All 201 cold invocations succeeded with zero incremental and object-cache reuse.
All audited units were native. All five LLVM counters were zero. The installations
omit the LLVM provider. The import checks cover codegen, JIT and the launcher
linker with `otool -L` and `nm -u`. The release isolation tests also passed.

## Protocol

The [same graph generator and workload](../layout/results.md#workload-and-hypothesis)
use 200 libraries, 32 extra modules in c199 and a program reading all libraries.
The API edit changes an exported constant. The body edit changes an ordinary
function without moving lines. The [monitor and ordering](../layout/results.md#protocol)
are unchanged. One 16-core Apple M3 Max, macOS 27.0.1 arm64, Zig 0.17.1,
LLVM 22.1.8 and nightly-2026-11-24 ran the arms serially. Cargo used 16 jobs,
locked offline strict debug, `ZRUST_INCREMENTAL=always` and `CARGO_INCREMENTAL=1`.
Each arm had its own checkout, tools, home, target and store. Cold trials start
from empty targets. A prepared build includes installation, excluding creation.
The first launch is a generated program, with no LSP phase.

The monitor accepted 66 of 70 triples on wide and 66 of 83 on deep. The logs
include interruptions and rejected rows. For each scenario the six accepted
orders are ABC, CBA, BCA, ACB, CAB and BAC. An interruption repeats the order
with a new value. Filter on `kept=1`, then pair by scenario and attempt. Each
monitor file concatenates the per-scenario logs with the scenario column added.
The load samples can miss short bursts. The machine slept while waiting between
trials. No accepted run spans a gap of more than three seconds.

## Does adaptive compact close the gap?

The second series uses independent targets and the same six orders. Here B (the
`reuse` column in the CSV) is **the updated driver** and C is the very same build
with `ZRUST_REUSE_COMPACT=adaptive`. A is still main. No data are pooled across
series. The monitor kept 66 of 78 wide triples.

| Edit | Main | Updated | With compact | C − A [min, max] | C − B | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 7.113 | 7.163 | 6.794 | -0.426 [-0.997, +0.435] | -0.369 | 5/6 · 5/6 |
| No change | 0.266 | 0.282 | 0.271 | +0.003 [-0.033, +0.014] | -0.009 | 2/6 · 5/6 |
| c199 body | 1.050 | 0.959 | 0.943 | -0.105 [-0.282, -0.062] | -0.006 | 6/6 · 3/6 |
| c199 API | 1.034 | 1.059 | 1.064 | +0.035 [+0.012, +0.050] | -0.012 | 0/6 · 4/6 |
| c100 body | 0.564 | 0.459 | 0.440 | -0.115 [-0.155, -0.107] | -0.019 | 6/6 · 5/6 |
| c100 API | 0.563 | 0.586 | 0.568 | +0.005 [-0.212, +0.103] | -0.023 | 2/6 · 5/6 |
| c0 body | 3.152 | 0.845 | 0.901 | -2.325 [-2.503, -2.128] | -0.067 | 6/6 · 4/6 |
| c0 API | 3.043 | 3.706 | 2.827 | -0.260 [-0.804, +0.155] | -0.852 | 4/6 · 6/6 |
| Prepared c199 body | 2.087 | 2.300 | 2.301 | +0.226 [+0.144, +0.749] | +0.026 | 0/6 · 3/6 |
| Prepared c0 body | 5.698 | 1.378 | 1.310 | -4.369 [-4.557, -4.088] | -0.041 | 6/6 · 5/6 |
| Prepared c0 API | 5.997 | 6.562 | 5.704 | -0.296 [-0.975, +0.978] | -0.963 | 5/6 · 5/6 |

[Raw triples](cross/wide/trials.csv), [paired deltas](cross/wide/summary.csv), [ranges](cross/wide/ranges.csv),
[decisions](cross/wide/decisions.csv), [CPU](cross/wide/load.csv), [sets](cross/wide/prepared.csv),
[checksums](cross/wide/tools.sha256), [imports](cross/wide/artifacts.txt).

Even without compact this repeat saw a median c199 API penalty of 43 ms
against main and a c100 API penalty of 18 ms. With compact the c199 penalty
was 35 ms and occurred in every pair. The c100 difference was smaller and
changed sign. Compact saved time on the wide c0 API workload, but prepared
c199 body edits cost an extra 226 ms against main and the large dependent
still used its ordinary layout. Keep compact opt-in. The wide set took
194,575,678 bytes with compact, 200,225,427 without and 199,724,702 on main.

The extra deep series stopped between triples when free disk space fell to
1.9 GiB. Its temporary targets used 2.7 GiB. The monitor had accepted 21 of
46 attempts, including three c199 API triples and no c100 API triples.
These [partial rows](cross/deep-incomplete/trials.csv),
[decisions](cross/deep-incomplete/decisions.csv) and
[load samples](cross/deep-incomplete/load.csv) are excluded from all comparisons.
The harness only fills in the trial eligibility column at the end of a group,
so the unfinished c199 API group still has zeroes there. The decisions file
records its monitor outcomes. The primary deep comparison completed all groups.

## Reproduction

Use a clean checkout of the harness revision on Apple Silicon and fresh output
paths. ReleaseFast builds the driver. It does not select the Cargo release profile.

```sh
mise install
mkdir -p .zig-cache/api-tools/main .zig-cache/api-tools/pr117
git archive dea7ec8ed8d668c9b63c4e4ae0a757fd2486b9de | tar -xf - -C .zig-cache/api-tools/main
git archive 13ef2584c2ccab14036996fad1278e3c99cfe27c | tar -xf - -C .zig-cache/api-tools/pr117
for tree in .zig-cache/api-tools/main .zig-cache/api-tools/pr117 .; do
  (cd "$tree" && mise install && mise run build -- -Doptimize=ReleaseFast -j3 --summary all) || exit 1
done
mise run test-bench-cargo
mise run test-reuse -- --adaptive
mise run build -- -Doptimize=ReleaseFast test-driver test-reuse test-generics-list test-cargo-sets test-cargo-jit -j3 --summary all

mise run bench-layout -- --base .zig-cache/api-tools/main/zig-out \
  --reuse .zig-cache/api-tools/pr117/zig-out --candidate fixed \
  --shape wide:50 --modules 3 --rounds 1 --monitor --out .zig-cache/api-check50
for g in wide deep; do
  mise run bench-layout -- --base .zig-cache/api-tools/main/zig-out \
    --reuse .zig-cache/api-tools/pr117/zig-out --candidate fixed \
    --shape "$g:200" --modules 32 --rounds 6 --monitor --out ".zig-cache/api-$g" || exit 1
done
for g in wide deep; do
  mise run bench-layout -- --base .zig-cache/api-tools/main/zig-out \
    --reuse zig-out --candidate adaptive --shape "$g:200" \
    --modules 32 --rounds 6 --monitor --out ".zig-cache/cross-$g" || exit 1
done
```
