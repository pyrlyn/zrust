---
title: "T55.2. Adaptive codegen for small dependents"
tags: [zrust, research]
---

# Adaptive codegen for small dependents

**Keep this experiment off by default. Do not merge on this evidence.**
It preserves the large library's edit granularity and reduces cold time versus unmodified
#117 in 11 of 12 paired comparisons. It beats main on cold time in only 3 of 12.
It also regresses in-place edits to the bottom library of the chain versus #117 in all
six primary pairs. The two later pairs split. The savings from skipping transitive
compiles already exist in
[the reuse implementation](../reuse.md).

## Time through first checked output

All times are seconds. A, B and C are main at the start, #117 without compact and
#117 with adaptive compact. The first three columns are medians of six observations.
Differences are medians of six within-triple differences. A negative difference favors C.
Subtraction of column medians can give a different sign, as in the wide cold row.
Brackets show the full paired range against B. The last column counts C wins against
each control. The linked data include all three pairings, per-arm ranges and rejected
attempts. A separate check of updated main follows the primary tables.

### Wide graph

| Edit | Main | Reuse | Adaptive | C − A | C − B [min, max] | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 7.191 | 7.829 | 7.019 | +0.133 | -0.785 [-1.507, -0.205] | 2/6 · 6/6 |
| No change | 0.234 | 0.249 | 0.245 | +0.015 | +0.008 [-0.123, +0.029] | 1/6 · 3/6 |
| c199 body | 0.970 | 1.222 | 1.180 | +0.201 | -0.043 [-0.200, +0.061] | 1/6 · 4/6 |
| c199 API | 0.983 | 1.373 | 1.356 | +0.378 | -0.023 [-0.057, +0.078] | 0/6 · 5/6 |
| c100 body | 0.529 | 0.701 | 0.654 | +0.131 | -0.063 [-0.125, -0.004] | 1/6 · 6/6 |
| c100 API | 0.531 | 0.887 | 0.851 | +0.322 | -0.032 [-0.072, +0.021] | 0/6 · 5/6 |
| c0 body | 3.065 | 1.038 | 1.026 | -2.036 | -0.021 [-0.158, +0.066] | 6/6 · 4/6 |
| c0 API | 2.898 | 3.487 | 2.797 | -0.018 | -0.608 [-1.320, +0.078] | 3/6 · 5/6 |
| Prepared c199 body | 1.966 | 2.572 | 2.549 | +0.592 | +0.004 [-0.099, +0.029] | 0/6 · 3/6 |
| Prepared c0 body | 5.528 | 1.547 | 1.544 | -3.982 | -0.018 [-0.179, +0.129] | 6/6 · 4/6 |
| Prepared c0 API | 5.963 | 6.823 | 6.302 | +0.142 | -0.690 [-0.939, +0.036] | 2/6 · 5/6 |

[Raw triples](wide/trials.csv), [paired deltas](wide/summary.csv), [ranges](wide/ranges.csv),
[decisions](wide/decisions.csv), [CPU](wide/load.csv), [sets](wide/prepared.csv),
[checksums](wide/tools.sha256), [imports](wide/artifacts.txt).

### Deep graph

| Edit | Main | Reuse | Adaptive | C − A | C − B [min, max] | C faster than A / B |
|---|---:|---:|---:|---:|---:|---:|
| Cold | 22.012 | 22.856 | 22.279 | +0.197 | -0.566 [-0.947, +0.380] | 1/6 · 5/6 |
| No change | 0.239 | 0.247 | 0.251 | +0.011 | -0.002 [-0.023, +0.020] | 1/6 · 4/6 |
| c199 body | 1.119 | 1.317 | 1.295 | +0.171 | -0.036 [-0.059, +0.167] | 0/6 · 5/6 |
| c199 API | 1.155 | 1.573 | 1.533 | +0.392 | +0.010 [-0.172, +0.626] | 0/6 · 2/6 |
| c100 body | 9.749 | 1.780 | 1.828 | -7.920 | +0.038 [-0.154, +0.087] | 6/6 · 2/6 |
| c100 API | 9.795 | 10.808 | 10.460 | +0.635 | -0.340 [-0.905, +0.186] | 1/6 · 4/6 |
| c0 body | 16.337 | 2.702 | 2.905 | -13.380 | +0.178 [+0.030, +0.444] | 6/6 · 0/6 |
| c0 API | 20.575 | 21.262 | 20.789 | -0.027 | -0.522 [-0.973, +2.439] | 3/6 · 4/6 |
| Prepared c199 body | 2.307 | 2.924 | 2.905 | +0.582 | -0.026 [-0.111, +0.052] | 0/6 · 4/6 |
| Prepared c0 body | 23.766 | 3.668 | 3.533 | -20.279 | -0.162 [-0.553, -0.009] | 6/6 · 6/6 |
| Prepared c0 API | 22.813 | 24.118 | 23.362 | +0.465 | -0.778 [-0.994, -0.050] | 0/6 · 6/6 |

[Raw triples](deep/trials.csv), [paired deltas](deep/summary.csv), [ranges](deep/ranges.csv),
[decisions](deep/decisions.csv), [CPU](deep/load.csv), [sets](deep/prepared.csv),
[checksums](deep/tools.sha256), [imports](deep/artifacts.txt).

## Direct check against updated main

Main advanced during the study. The changes through
`0a4c23a0dbe5016f9eae4b4e41e8b65ea8365ce0` touched the separate MIR tools.
A fresh build at the same path reproduced the shim byte for byte. The five Mach-O
files differed only in their UUIDs, debug object timestamps and cache path components,
and signatures. The [SHA-256 comparison](main.csv) includes the full files and an
in-memory comparison after zeroing LC_UUID payloads, LC_CODE_SIGNATURE blobs and N_OSO
timestamps, and replacing the N_OSO object directory hash with zeros. All actual runs
used the original signed files.

We reran every scenario with this new main and the same B and C binaries in fresh
directories. These are two accepted triples per row (ABC and CBA), kept separate from
the six primary triples. Both cold pairs in each graph favored C over B. The c100
and c199 API edits were slower than updated main in both pairs on both graphs.
The deep c0 body penalty against B was mixed in this check (−0.060 and +0.058 s).
The deep no-change row also varied, with C slower by 0.026 and 0.263 s against B.
Two observations provide a cross-check only. The evidence does not establish
a general speedup or a stable cost for every scenario.

The wide check kept 22 of 41 triples. The deep check kept 22 of 52 triples.
These 132 builds add 528 checked launches. The table gives medians in seconds.

| Edit | Wide main → B → C, s | Deep main → B → C, s |
|---|---:|---:|
| Cold | 7.503 → 8.591 → 8.057 | 23.232 → 24.339 → 23.642 |
| No change | 0.248 → 0.323 → 0.282 | 0.261 → 0.280 → 0.424 |
| c199 body | 1.022 → 1.348 → 1.391 | 1.138 → 1.418 → 1.708 |
| c199 API | 1.005 → 1.462 → 1.370 | 1.235 → 1.653 → 1.609 |
| c100 body | 0.582 → 0.804 → 0.794 | 9.830 → 2.036 → 1.886 |
| c100 API | 0.580 → 0.995 → 0.900 | 10.240 → 12.314 → 12.226 |
| c0 body | 3.595 → 1.201 → 1.145 | 18.275 → 3.267 → 3.266 |
| c0 API | 3.179 → 3.980 → 3.146 | 19.866 → 21.068 → 19.163 |
| Prepared c199 body | 2.243 → 2.783 → 2.786 | 2.240 → 2.768 → 2.791 |
| Prepared c0 body | 5.400 → 1.640 → 1.579 | 22.714 → 3.680 → 3.259 |
| Prepared c0 API | 6.076 → 6.535 → 6.075 | 21.819 → 22.742 → 22.158 |

**Wide** [raw trials](current/wide/trials.csv), [paired deltas](current/wide/summary.csv), [ranges](current/wide/ranges.csv), [decisions](current/wide/decisions.csv), [CPU](current/wide/load.csv), [sets](current/wide/prepared.csv), [checksums](current/wide/tools.sha256), [imports](current/wide/artifacts.txt).

**Deep** [raw trials](current/deep/trials.csv), [paired deltas](current/deep/summary.csv), [ranges](current/deep/ranges.csv), [decisions](current/deep/decisions.csv), [CPU](current/deep/load.csv), [sets](current/deep/prepared.csv), [checksums](current/deep/tools.sha256), [imports](current/deep/artifacts.txt).

## Where the time and space went

| Graph | Arm | Cold build, s | First run, s | Native units | Cold target, MB | Prepared store, MB |
|---|---|---:|---:|---:|---:|---:|
| Wide | A | 7.098 | 0.096 | 6421 | 930.17 | 199.72 |
| Wide | B | 7.716 | 0.113 | 6421 | 930.53 | 200.23 |
| Wide | C | 6.911 | 0.105 | 3888 | 919.29 | 194.58 |
| Deep | A | 21.912 | 0.099 | 4314 | 941.46 | 190.92 |
| Deep | B | 22.711 | 0.126 | 4314 | 941.83 | 191.42 |
| Deep | C | 22.178 | 0.103 | 948 | 926.89 | 183.91 |

Each column has its own median except for the one prepared store per arm and graph.
MB means 1,000,000 bytes. C reduces target size by 1.2% wide and 1.6% deep against B.
The prepared store shrinks by 2.8% and 3.9%. The reduction in unit count is much larger than the reduction in bytes.

- **Cold build.** C used four units in 149 wide and 198 deep libraries. c100 went
  from 21 to 4. c0 kept 64 and c199 kept 85. Paired build time fell by 0.777 s wide
  and 0.538 s deep against B. Paired first run changed by only −0.004 and −0.008 s.
  On the chain, reducing total codegen work leaves the dependency order unchanged.
- **Local edits.** All three arms replaced exactly one object in the edited library.
  In C the median c199 body/API replacement was 196400/196936 bytes wide and
  196384/196848 bytes deep. B differed by eight bytes. For c100, C replaced
  194104 bytes wide and 194112 bytes deep on both edits. The multi-megabyte
  replacement seen with blanket compact in #130 did not recur. The paired c199 time
  ranges against B span zero. There is still a cost compared with main, especially
  on a local c199 API change or a stored c199 body change.
- **Deep c0 body.** With an existing target the paired C minus B difference was
  +0.178 s, from +0.030 to +0.444 s. Build alone rose by 0.185 s, from +0.031
  to +0.350 s. First run changed by −0.002 s. Both arms compiled only c0,
  reused 63 of its 64 units and restored 200 other results. No four-unit crate
  compiled on that edit. The adaptive path inspects the root before the reuse
  decision. These data do not isolate that read from validation and filesystem
  costs. With a prepared store the sign reversed, with C faster by 0.162 s.
- **API changes.** Both layouts recompiled all affected units. C recovered 0.778 s
  against B on the deep prepared c0 API change and still cost 0.465 s against main.
  The wide c100 and c199 API edits were slower than main in every pair. Reducing
  unit count does not resolve the overall API cost.

### Live rustc calls

| Edit | Wide A → B → C | Deep A → B → C |
|---|---|---|
| Sources | 201 → 201 → 201 | 201 → 201 → 201 |
| No change | 0 → 0 → 0 | 0 → 0 → 0 |
| c199 body | 2 → 1 → 1 | 2 → 1 → 1 |
| c199 API or prepared c199 body | 2 → 2 → 2 | 2 → 2 → 2 |
| c100 body | 2 → 1 → 1 | 101 → 1 → 1 |
| c100 API | 2 → 2 → 2 | 101 → 101 → 101 |
| c0 body | 152 → 1 → 1 | 201 → 1 → 1 |
| Prepared c0 body | 152 → 2 → 2 | 201 → 2 → 2 |
| c0 API, in place or prepared | 152 → 152 → 152 | 201 → 201 → 201 |

The app is restored in place on a body change. A prepared set omits it, so the app
compiles together with the edited library. An additional [50-library check](wide50-check.csv)
confirmed 40 → 1 in place and 40 → 2 prepared. This functional run under load
contributes no times to the comparison.

## Validation and limits

The primary series kept 66 of 74 wide and 66 of 114 deep triples, yielding 396 builds
and 1584 verified launches. All six orders are represented once in each group. The monitor
recorded 671 and 1965 readings in retained triples. External compiler CPU was zero on
wide and reached 7.9% on deep. Four deep triples had a single nonzero reading each.
Dropping the affected c0 body triple leaves all five in-place comparisons slower than B.
Free disk space was low toward the end. One severely interrupted deep prepared API
triple had a monitoring gap and is present only in rejected rows. Treat the results as
specific to this host and workload.

Each row checks the embedded hash in the `lib.rmeta` member of each of the c0, c100 and
c199 archives against its standalone metadata. In B and C, c0 retained a single hash
across in-place body changes and each accepted API change at each site produced a distinct
hash. The independent output checks detect a stale body even with an unchanged hash.

The shim's private append-only log counts actual compilations, including invocations
that reuse every unit. Cargo may replay diagnostics. Audit totals alone cannot count live
work on edits. Every cold row had 201 successful invocations, no object or incremental
reuse and one native unit for each regular unit. All recorded backend units were native
and all five LLVM counters were zero. The six-file installations omitted the LLVM provider.
`otool -L` and `nm -u` found no LLVM or ORC references in the generator, runner or linker.
The existing profile test verified release isolation with the flag unset and again
with `ZRUST_REUSE_COMPACT=adaptive`.

The [adaptive regression log](adaptive-check.txt) covers the 32768 → 32769 → 32768 byte
transition, distinct targets, an explicit eight-unit override, signature, generic,
inline, constant, const function, macro, feature and compiler-wrapper changes. The
compiler identity check modifies the wrapper, without switching away from the pinned
nightly. Other checks include damaged artifacts, a failed metadata publication,
a changed generic list and native inputs.

## Comparison

| Arm | Revision | Setting |
|---|---|---|
| A | main `c3f65ada4ccf2d2020e640b6ccc72c41dc6df0cb` | Strict native debug |
| B | [#117](https://github.com/pyrlyn/zrust/pull/117) `c2d366d69690f53b8a5c9ebf37cffd5c4dcaf49a` | Reuse, ordinary layout |
| C | #117 `a841f4ac362bb0c17743d765c4d6c150fb5b8593` | Reuse with `ZRUST_REUSE_COMPACT=adaptive` |

The common ancestor of A and B is `2e3ba642b5bf620fea7d3ddd0949b1a17ddd5158`.
A includes other changes such as [#131](https://github.com/pyrlyn/zrust/pull/131).
Use C minus B for the effect of the new policy, including its eligibility checks. A is
the main revision at the start of the experiment. The [harness](../../../../scripts/bench_layout.py)
was ported in `0b016a8b81578a7f01212ce023e211d21da6b1df`. It uses the existing growth
generator, offline Cargo configuration, set installer, live shim counters and backend audit.

### Workload and hypothesis

[The earlier experiment](https://github.com/pyrlyn/zrust/pull/130) applied four codegen
units to every eligible dependent. It made small edits in the largest dependent expensive.
The hypothesis here is that reducing unit count for small libraries can save cold work while
preserving the large library's incremental granularity. The 32 KiB cutoff separates the two
sizes in this fixture. It is a heuristic, with no claim of optimality on real projects.
The [driver rules](../../../ZJIT.md#optional-layout-for-small-dependents) are opt-in.

Both graphs have 200 libraries plus an app that calls every library. In the wide graph
50 leaves feed 150 dependents, each using c0 and at most one more leaf. In the deep graph
each library above c0 depends on its immediate predecessor. Every ordinary library has
60 public functions plus its entry point. The last library has another 32 inline modules
with the same payload. The app observes every module's result.

| Edit site | Bytes wide / deep | Body change | API change |
|---|---:|---|---|
| c199, large dependent | 857995 / 857972 | Private function in final module | Exported constant used by the outer entry point |
| c100, small dependent | 26022 / 26023 | Private function | Exported constant |
| c0, leaf | 25756 / 25756 | Private function affecting downstream calls | Exported constant |

Each edit replaces one four-digit value without moving other lines. These are deliberately
different from signature changes, which the correctness test covers separately. The 403
generated source files and manifests on each graph matched the previous T58 snapshots
byte for byte before lockfile generation. SHA-256 of the concatenated files in sorted
relative path order was `2b017d69c99c0b2db3d75cbce383bb7a3e1e229cabff24c92887825b588e1273`
for wide and `0261d16c94e5674bbab7aa598d9e5d9eba6e1ee4b83c1337029e59e45a1e25a6` for deep.

### Protocol

One 16-core Apple M3 Max, macOS 27.0.1 arm64, Zig 0.17.1 and nightly-2026-11-24.
Each installation has a private Cargo home, checkout, target and prepared store.
The driver runs locked, offline strict debug builds with 16 Cargo jobs and
`CARGO_INCREMENTAL=1 ZRUST_INCREMENTAL=always`. No profiler or tracing wrapper runs.
The recorded times are wall seconds for the build, first program run and their sum.
Three further launches also check stdout. A Python calculation independent of the generated
Rust supplies the expected result. These are generated programs, with no LSP phase.

Every source build starts from an empty target without a set. The last such target feeds
the no-change group, then in-place changes in the order c199, c100, c0, body before API.
Each prepared trial installs the original libraries into a fresh checkout. Set creation
is a separate one-time operation, excluded from comparisons. Installation is timed inside
the build. The set omits the app. Target bytes count hard links once per device and inode.
New object bytes count replaced incremental objects in the edited library only, using
device, inode and modification time. Prepared rows have no previous target for that count.

Six accepted triples per scenario rotate ABC, CBA, BCA, ACB, CAB, BAC. A rejection
repeats the order with another edit. The preceding state advances equally on all arms.
The [monitor](../../../../scripts/bench_quiet.py) requires five consecutive quiet readings
before each triple. On this 16-core host 100% means one core. The preflight requires
less than 350% outside CPU including file services, peak below 90%, external compilers
below 10%, one-minute load at most 22 and a process snapshot within 500 ms.
During each triple it excludes its own process tree, logs file services separately and
rejects any external compiler sample at 10% or above, two consecutive readings above
400% outside CPU or 100% for one process, or a sampling gap over three seconds.
This samples activity roughly once a second and can miss shorter interruptions.

## Reproduction

Start from `a841f4ac362bb0c17743d765c4d6c150fb5b8593` in a fresh checkout
on Apple Silicon with the two control revisions available locally. Use unused output directories. The optimization
level below builds the driver. All timed Cargo builds use the debug profile.

```sh
mise install
mkdir -p .zig-cache/controls/main .zig-cache/controls/reuse
git archive c3f65ada4ccf2d2020e640b6ccc72c41dc6df0cb | tar -xf - -C .zig-cache/controls/main
git archive c2d366d69690f53b8a5c9ebf37cffd5c4dcaf49a | tar -xf - -C .zig-cache/controls/reuse
for tree in .zig-cache/controls/main .zig-cache/controls/reuse .; do
  (cd "$tree" && mise install && mise run build -- -Doptimize=ReleaseFast -j3 --summary all) || exit 1
done

mise run test-bench-cargo
mise run test-reuse -- --adaptive
mise run build -- -Doptimize=ReleaseFast test-driver test-reuse test-generics-list test-cargo-sets test-cargo-jit -j3 --summary all

for graph in wide deep; do
  mise run bench-layout -- --base .zig-cache/controls/main/zig-out \
    --reuse .zig-cache/controls/reuse/zig-out --shape "$graph:200" \
    --modules 32 --rounds 6 --monitor --out ".zig-cache/scale-$graph" || exit 1
done
```

The harness writes trials, paired comparisons and prepared sizes at the root of each
output directory. Each scenario has its own decisions and CPU log. The published copies
of the latter two concatenate these files with the scenario name in the first column.
Select `kept=1`, match arms on scenario and attempt, and subtract within each triple.
The range files group the selected rows by scenario, arm and measure.

For the direct check use a fresh main control at
`0a4c23a0dbe5016f9eae4b4e41e8b65ea8365ce0` in the same location, preserving the
other two installations. Repeat the loop with `--rounds 2` and
`--out ".zig-cache/rerun-$graph"`. For the small functional check use
`--shape wide:50 --modules 3 --rounds 1` with an unused output path and no timing claims.
