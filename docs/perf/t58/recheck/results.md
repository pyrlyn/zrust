---
title: "T58. API misses and prepared storage on a wide graph"
tags:
  - zrust
  - research
---

# API misses and prepared storage on a wide graph

The [first prototype](../results.md) blocked downstream frontends while checking a leaf that could
already be known to have changed. The prepared store also copied retained files under two names.
Both experiments below use main `caa205cc86942d87a6fd0f23d77e49ce931b2b69` as A. They preserve
the earlier strict debug fixture, source checksum and compiler identity checks. Release is unchanged.

## Reject a miss before waiting

B at `a9f84b927058723489a6bc0b278a5d9214e70e61` implements two independent checks.

1. Store a digest of the ordered dependency crate hashes alongside the complete dependency proof.
   On metadata notification, read only the first 40 bytes of each current rmeta. If that digest
   changed, start rustc immediately. A match still requires the original producer locks, successful
   leaf exit, full metadata, generic list, flags, environment, dependent source and artifact checks.
   A rebuilt dependent records a new proof, so the next ordinary body edit can hit again.
2. While preparing the set, identify the second names of retained outputs by inode. Store a single
   validated payload and mark its placement in the manifest. Recreate the local hard link inside the
   private clone during installation. The shared store never becomes writable through that link.
   Missing or damaged outputs still take the normal compilation path.

In six accepted alternating pairs, median total seconds were as follows. The last column counts
pairs with lower B time. These totals include the first checked program exit.

| Scenario | A median [min, max] | B median [min, max] | Lower in B |
|---|---|---|---:|
| Sources | 1.999 [1.718,2.351] | 2.040 [1.844,2.336] | 2/6 |
| No change | 0.162 [0.149,0.178] | 0.160 [0.150,0.182] | 3/6 |
| Body | 1.051 [0.981,1.101] | 0.619 [0.516,0.656] | 6/6 |
| API | 1.048 [0.992,1.167] | 1.084 [1.034,1.158] | 2/6 |
| Prepared body | 1.469 [1.377,1.613] | 0.613 [0.606,0.652] | 6/6 |
| Prepared API | 1.455 [1.368,1.556] | 1.545 [1.448,1.674] | 1/6 |

The prepared store fell from the prior 74,893,219 bytes to 43,782,489 bytes against 43,701,502 for A.
The early check alone still left API overhead. That result prompted the second experiment.
[All observations](early/reuse.csv), [medians and ranges](early/summary.csv),
[paired differences](early/differences.csv), [store](early/prepared.csv), [decisions](early/pairs.csv),
[CPU](early/load.csv), [imports](early/artifacts.txt) and [tool hashes](early/tools.sha256).

## Measure the cost of object count

B at `1bc2e6ba0b9920c16a1ed764b2af176907798389` adds `ZRUST_REUSE_COMPACT=1` to the previous opt-in.
When a dependent must compile, it limits codegen to four units unless the caller chose a layout.
The changed leaf and the program retain their original layout. A distinct target namespace prevents
accidental use of a session with different settings. Fewer codegen units reduce object and incremental
file work but can increase work for a later edit inside a large dependent. This separate flag is for
evaluating that tradeoff on the measured graph.

Six accepted pairs with the four-unit option gave the following seconds. The median difference is
computed per pair before taking the median. It can differ from subtracting two column medians.

| Scenario | Build A → B | Total A median [min, max] | Total B median [min, max] | Median B − A total | B lower |
|---|---|---|---|---:|---:|
| Sources | 1.800 → 1.762 | 1.979 [1.762,2.320] | 1.942 [1.648,2.328] | −0.039 | 4/6 |
| No change | 0.069 → 0.069 | 0.164 [0.146,0.182] | 0.162 [0.155,0.167] | −0.004 | 4/6 |
| Body | 1.014 → 0.458 | 1.101 [1.008,1.173] | 0.549 [0.494,0.585] | −0.549 | 6/6 |
| API | 1.098 → 0.791 | 1.188 [1.012,1.281] | 0.880 [0.765,0.951] | −0.327 | 6/6 |
| Prepared body | 1.407 → 0.536 | 1.499 [1.340,1.647] | 0.629 [0.601,0.678] | −0.869 | 6/6 |
| Prepared API | 1.389 → 1.318 | 1.477 [1.420,1.575] | 1.410 [1.339,1.599] | −0.063 | 5/6 |

All twelve API builds were faster with the flag. The smallest build difference was 33 ms on the prepared
path. In pair 18 the candidate's first launch took 257 ms and total elapsed was 57 ms higher.
Body edits in either layout made Cargo schedule 40 units. B compiled only c0 and app, with 38 hits. API
edits ran all 40 compilers with no hits. The prepared store was 43,698,723 → 42,347,402 bytes. This is
43.5% below the previous prototype's 74,893,219 bytes and 3.1% below this main installation. Cold target
medians were 204,386,720 → 201,599,374 bytes, counting hard links only once.

**Decision.** Use both switches together for this experiment. The early check by itself did not remove the
API cost. The combination removed the observed build regression on the wide graph. Cold and unchanged
times overlapped substantially. There is no claim of faster cold builds, no evidence for a general four-unit
policy on large or deep graphs, and no change to production defaults. Keep the draft open.

[All observations](compact/reuse.csv), [medians and ranges](compact/summary.csv),
[paired differences](compact/differences.csv), [store](compact/prepared.csv), [decisions](compact/pairs.csv),
[CPU](compact/load.csv), [imports](compact/artifacts.txt) and [tool hashes](compact/tools.sha256).

## Protocol and reproduction

Apple M3 Max, 16 cores, macOS 27.0.1, Zig 0.17.1 and nightly-2026-11-24. Same locked offline
`wide:50` graph, 16 jobs, incremental mode always on, separate targets and installations. Each attempt
starts from a new source tree. Check four launches per row and include only the first in total. The cold
rows have 51 live compilations and no cached or reused units. The baseline and first B report 1573
native units, the compact B reports 927. All LLVM counters are zero. The runner, launcher writer and
generator have no LLVM or ORC imports. The native installations omit the LLVM provider.

The [load monitor](https://github.com/pyrlyn/zrust/blob/4249d2b94af712b92d4452e33ad2faccab4d2029/scripts/bench_quiet.py)
samples the process tree once a second. A core is 100%. Wait for five observations with outside CPU
under 350%, the largest non-file-service task under 90% and outside compiler use under 10%.
Reject the whole pair at 10% outside compiler use or at two consecutive samples above 400% outside
CPU or 100% for a single outside process. File notifications and on-access scanners are included
in the preflight total and recorded separately during the run. They respond to output volume and
remain part of the elapsed time. The monitor detects competing workloads, not every transient spike.
Each rejection keeps the raw data and repeats the same AB or BA order. These checks use no timings
from either arm. The first series retained six of eleven attempts. The compact series retained six of fifteen. Outside
compiler CPU peaked at 0.0% and 5.6% in accepted samples, respectively. Median non-file-service CPU was
228% and 233% across 16 cores. File-service peaks reached 491% and 469%. These windows were free from
sustained competing compute jobs under this rule. Background activity and filesystem contention remain
visible. Each series is compared only to its own alternating baseline.

Use the [baseline build instructions](../results.md#reproduce) and a local copy of the pinned monitor.
The driver and the ordinary benchmark build and run from this branch alone. The following local
mise task runs the external observer from a checkout of #129 with the benchmark from this branch.
Use a fresh output directory for each command.

```sh
mise install
mise run build -- -Doptimize=ReleaseFast -j3
mise run test-body-reuse
mise run test-body-reuse -- --compact
mise run build -- -Doptimize=ReleaseFast test-driver test-generics-list test-cargo-sets -j3 --summary all
export OBSERVER=/absolute/path/to/t57/scripts/bench_quiet.py
mkdir -p .zig-cache/observe
cat > .zig-cache/observe/mise.toml <<'TOML'
[tasks.pair]
run = 'cd ../.. && python3 -B "$OBSERVER" bench_body'
TOML
(cd .zig-cache/observe && mise run pair -- --base "$BASE" --shape wide:50 --rounds 6 --out .zig-cache/early)
(cd .zig-cache/observe && mise run pair -- --base "$BASE" --shape wide:50 --rounds 6 --out .zig-cache/compact --compact)
```

For exact installation provenance, use the respective B revision for each series. For an unmonitored
functional run use `mise run bench-body -- --base "$BASE" --shape wide:50 --rounds 1 --out .zig-cache/check --compact`.

The [ordinary](early/checks.txt) and [compact](compact/checks.txt) integration checks hold c0's proof lock
until c1 starts on an API change. The next two edits of the private body skip c1. Both sets of checks
also verify the actual program output, the rmeta and rlib hashes, invalidations and the independence of
the installed files from the store. The test that changes the reported compiler version uses the same
pinned compiler for compilation.
