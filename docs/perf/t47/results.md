---
title: "T47: cold starts of rust-analyzer"
tags:
  - zrust
  - research
---

# T47: cold starts of rust-analyzer

How to run and read these files: [cold-start.md](../cold-start.md). All
times are seconds.

## From sources: 37.46 s median, 42.01 s p95

An empty target, dependencies downloaded, nothing compiled. 20 alternating
rounds, [raw rows](cold.csv).

| | Stock nightly p50 | p95 | ZRust native p50 | p95 |
| --- | ---: | ---: | ---: | ---: |
| Cargo, start to exit | 36.67 | 41.62 | 36.82 | 41.46 |
| Server launch through initialize | 2.86 | 3.00 | 0.38 | 0.53 |
| First checked symbol | 0.010 | 0.013 | 0.003 | 0.003 |
| **Total to the correct response** | **39.60** | **44.81** | **37.46** | **42.01** |

Each percentile is taken on its own column, so the columns do not add up.
The single cold observation of [T46](../t46/results.md), 40.85 s, lies
inside this range. The machine was shared and became slower during the
series: the ZRust median is 34.3 s over rounds 1 to 9 and 39.8 s over
rounds 10 to 20, and the stock one 35.3 and 41.2 s. Taken round by round,
ZRust answers 1.2 s earlier at the median and in 17 rounds of 20. The gain
is all in the launch. Its build is 1.3 s slower at the median and is slower
in 16 rounds of 20.

Every ZRust row has 240 audited compiler calls, 6,335 native codegen units,
no reused unit and no cache hit. The counters of the LLVM backend (load,
compile, helpers, inspection, version) are zero in all of them.

## What the build does

Cargo schedules 214 compilations of crates, the program, and 24 build
scripts that are compiled and then run ([units](units.csv)). 37 of the
units belong to the workspace. All of them are needed: the server links every crate
of the graph.

Sums of rustc's passes over parallel processes, from one instrumented ZRust
build ([phases](phases.csv)):

| Part of the graph | Compilations | Expansion, resolution | Analysis | Items to generate | Metadata | Codegen | Link | Total |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Workspace crates and the program | 35 | 3.3 | 15.0 | 12.7 | 0.6 | 17.5 | 1.6 | 54.5 |
| Third-party crates for the target | 158 | 8.2 | 18.4 | 1.9 | 1.5 | 9.5 | 2.2 | 44.1 |
| Proc macros and their libraries | 23 | 1.1 | 4.5 | 1.5 | 0.2 | 3.6 | 4.1 | 15.8 |
| Build scripts | 24 | 0.3 | 0.2 | 0.2 | 0.0 | 3.4 | 5.3 | 10.1 |

- `Codegen` is rustc's pass around ZRust: lowering to ZRMIR, encoding it and
  waiting for the objects. The process with ZJIT in it, `zrust-codegen`,
  used 16.5 s of processor time in the whole build.
- `Link` of the program, which makes its native launcher, is 0.34 s.
- Running the 24 build scripts took 7.8 s in sum in the uninstrumented
  build and 2.8 s in the stock one. No script ran longer than 0.7 s. They
  run beside other work.
- Passes outside these columns make up the rest of the total.

## What keeps it from 3 s

**The chain of metadata.** The longest chain of units is proc-macro2, quote,
syn, serde_derive, serde, triomphe, salsa, stdx, parser, syntax, span, tt, cfg,
base-db, hir-expand, hir-def, hir-ty, hir-ide, hir, ide-db, ide-assists,
ide, and the library and the program of rust-analyzer. A crate starts when
the metadata of the one before is written, so faster code generation moves
this chain only at its end.

**The frontend alone takes 14 s.** `cargo check` expands, resolves and
analyses the same crates, and generates code for host tools only. Five
rounds, [raw rows](frontend.csv), medians:

| | 1 frontend thread | 8 frontend threads |
| --- | ---: | ---: |
| From nothing | 23.68 | 14.10 |
| Third-party units in place, workspace from sources | 18.41 | 9.06 |

These are the measured limits for a build that runs this frontend over
these crates, whatever generates the code. With code generation costing
nothing:

- a start **from sources stays above 13.9 s**, the fastest of the five;
- a start with only **third-party** crates prepared **stays above 8.9 s**.

Generating functions lazily, when the server first calls them, therefore
cannot reach 3 s in either scenario: it can save the 23 s between the two
builds at most, and keeps the 14. Below 3 s the frontend must not run over
crates that did not change. That is the prepared set of T47.2. From
sources, where no prepared result is allowed, it takes a frontend that
works on demand: one resident process for all crates, which passes their
metadata on in memory and analyses a function body only when something asks
for it. That is a change of rustc, not of the code generator.

## From a prepared set: 8.96 s median, 11.89 s p95

An empty target and a clean checkout with one edited crate. A
[prepared set](../../CARGO_SETS.md) supplies compiled dependencies, and
Cargo confirms each of them by its own fingerprint. 20 rounds in rotating
order, [raw rows](prepared-cold.csv):

| In place before the build | Compiler calls | Install p50 | Cargo p50 | Total p50 | Total p95 |
| --- | ---: | ---: | ---: | ---: | ---: |
| Third-party packages | 36 | 0.29 | 37.56 | 38.26 | 41.28 |
| Every package but the edited one | 2 | 0.40 | 8.53 | **8.96** | **11.89** |
| Control: the target of the row above, same edit | 0 | | 0.32 | 0.73 | 1.50 |

The install is part of Cargo's column. The control reuses the finished
project and is not a cold start.

**No cold scenario is under 3 s.** In the best one two compilations are
left, the library of rust-analyzer and its program. An instrumented build
of it spent 6.98 s in rustc for the library and 0.65 s for the program
([passes](prepared-phases.csv)): 2.08 s in lowering and code generation,
1.97 s collecting the items to generate and 1.50 s in analysis, on a shared
machine.

This series ran under another load than the one from sources above, so the
two are not compared with each other. Six more rounds alternate them,
[raw rows](paired-cold.csv):

| | Total p50 | Slowest of 6 |
| --- | ---: | ---: |
| ZRust, third-party packages prepared | 32.27 | 32.98 |
| ZRust, from sources | 38.12 | 39.11 |
| Stock nightly, from sources | 37.73 | 47.02 |

Prepared third-party packages save 5.9 s of wall time although they save
204 of 240 compilations: the workspace's own chain of crates takes the
rest, and the frontend bound above allows no less than 8.9 s.

Making a set is a full build and is not in these rows
([costs](prepared.csv)): 47.3 s for the third-party packages, 1,736 files
and 273 MB, and 44.9 s for every package but the edited one, 2,012 files
and 751 MB. The store is local, so nothing is loaded over a network.

A correct hit is not enough to trust a set. `tests/support/cargo-sets.sh`
changes a dependency in the lockfile, features, flags, the SDK, the ZRust
installation and an input of a build script, and puts an object of the LLVM
backend in place of a stored one. Each is a named miss, except the input of
the build script, where the set is used and Cargo itself compiles what
depends on it again.

## New crates on more threads: 4.35 s median, 4.39 s p95

T47.3 changes three things in native dev builds through `zrust cargo`:

- rustc gets 8 frontend threads for a crate it has not compiled before and one
  for a crate it has. The shim encodes codegen units on the same threads.
- The shim asks rustc's collector queries on all of these threads before
  rustc's own collector walks the graph.
- The proc macros of a prepared set are mapped once while it is put in place.
  The system examines a library at its first mapping, and rustc waited for one
  after another.

Ten rounds in rotating order, [raw rows](threads-cold.csv). `Before` is main at
`ad44d10`. Both use the native runner with the parallel link of
[T45](../t45/runner-link.md). With ten rows the p95 is the slowest one.

| In place before the build | Stock nightly p50 / p95 | Before p50 / p95 | After p50 / p95 |
| --- | ---: | ---: | ---: |
| Sources of the dependencies | 40.38 / 43.01 | 38.75 / 40.87 | **23.84 / 25.13** |
| Third-party packages | | 33.36 / 33.89 | **17.26 / 17.69** |
| Every package but the edited one | | 8.14 / 10.45 | **4.35 / 4.39** |
| Control: the target of the row above, same edit | | 0.51 / 0.56 | 0.52 / 0.55 |

It is faster in all ten rounds of each cold scenario. Both sides compile the
same 6,335, 5,779 and 388 codegen units, reuse none and have zero in every
counter of the LLVM backend. Making a set is faster too
([costs](threads-prepared.csv)): 41.1 to 26.1 s for the third-party packages,
41.5 to 27.4 s for every package but the edited one.

**No cold scenario is under 3 s.** The symbol is answered from one file. For an
answer that needs the whole workspace, see the next section. That time is the
server's own and is not a subject of these changes.

### Step by step

The total with every package but the edited one in place, except where noted.
Compare only within a row, because the load changed between the series
([raw rows](steps.csv)):

| Step | Rounds | Without p50 | With p50 | Kept |
| --- | ---: | ---: | ---: | --- |
| 8 frontend threads, parallel encoding | 8 | 8.23 | 5.49 | yes |
| Proc macros mapped during the install | 8 | 5.51 | 5.05 | yes |
| Collector queries ahead of the collector | 8 | 4.70 | 4.23 | yes |
| Units sent to the code generator as they are encoded | 16 | 4.52 | 4.46 | no, within the noise |
| 8 threads for the program as well as its library | 8 | 4.25 | 4.22 | no gain of its own |
| 8 threads for proc macros and build scripts, from sources | 5 | 24.35 | 24.84 | no |

A crate counts as compiled before when the shim recorded its size, so the
program of a new library now gets 8 threads too: it is a new crate like any
other.

### Edits and a change of features

Main at `b7878a6` against this change, [raw rows](threads-edits.csv). Each
round of the feature change starts from the same restored target and sources.

| | Rounds | Before p50 / p95 | After p50 / p95 |
| --- | ---: | ---: | ---: |
| Body edit to the checked symbol | 20 | 2.70 / 2.78 | 2.66 / 2.78 |
| Feature change to the checked symbol | 8 | 35.24 / 35.56 | **19.46 / 20.47** |

An edit does not change: an incremental session is continued on one thread. In
the first version a crate with other features was taken for one compiled before,
because rustc's session directories carry only the crate's name. It is now
recognized by its own record.

### What it costs: memory

With several threads the encoded units of a crate are all in memory at once. The
peak resident memory of rustc in one build from sources, the largest crates
([raw rows](threads-memory.csv), taken at `1e66e12`):

| Crate | Before, MiB | After, MiB |
| --- | ---: | ---: |
| `hir_ty` | 1,479 | 2,000 |
| `rust_analyzer` | 1,064 | 1,398 |
| `hir_def` | 1,010 | 1,338 |
| `ide_assists` | 725 | 977 |

`ZRUST_FRONTEND_JOBS=1` goes back to one thread.

### What is left

With one edited package, `cargo check` of that package alone takes 1.97 s on 8
threads and 3.22 s on one ([raw rows](threads-frontend.csv), five rounds). The
install (0.34 s) and the launch (0.22 s) come on top, so a build that runs this
frontend over the package and then generates code for nothing takes about 2.5 s.
The 1.8 s above that are the collection, lowering and code generation of the
whole library and the program. They can shrink only if functions are compiled
when they are first called, which needs a compiler that stays alive after Cargo
has its metadata. That is in `ideas.md` for the owner to decide. One second also
needs a frontend that works on demand.

## The first definition in the real workspace

The table above ends at a document symbol, which the server answers from
one file. To go from `rust_analyzer::version()` in `bin/main.rs` to its
definition in `version.rs`, the server first loads the workspace with
Cargo and then analyses it. Five alternating rounds, [raw rows](workspace.csv),
counted from the launch of the built server. With five rows the p95 is the
slowest one.

| Server, settings | Definition p50 | p95 | Server says it is ready p50 | p95 |
| --- | ---: | ---: | ---: | ---: |
| Stock, default | 33.05 | 55.98 | 33.55 | 56.76 |
| Stock, deferred | 43.82 | 45.63 | 1.99 | 2.10 |
| ZRust, default | 63.55 | 100.59 | 64.56 | 101.54 |
| ZRust, deferred | 90.98 | 91.65 | 2.75 | 2.89 |

- `Deferred` turns off cache priming, proc macros and build scripts in the
  server. It then reports that it is ready in under 3 s, **but the first
  definition comes later than with the default settings**: what priming does
  on several threads is done on one when the question arrives. Nothing is
  gained by putting this work off.
- The time is spent in unoptimized server code, after the build. ZRust's
  debug code takes 1.9 to 2.1 times as long here as the stock debug code.
  rust-analyzer's dev profile optimizes eight of its dependencies, and the
  native mode compiles those as it compiles every debug crate.
- In the default settings the first one or two rounds took about 100 s with
  ZRust and the first took 56 s with the stock server. The later ones are
  steady. The cause was not looked into.
- Build and definition together take over a minute from a cold start from
  sources in either mode. No row in this file may be read as a fast
  semantic start.

## Conditions

- Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1, SDK 27.3, a shared machine.
- rust-analyzer `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`, its lockfile
  unchanged.
- ZRust `6646f72`, `mise run build`, installed without its LLVM library.
- rustc `20fe935d50367c0ff8872c2ebfa050c5c99d9201` (nightly-2026-11-24).
- Both modes: 16 jobs, offline, locked, `CARGO_INCREMENTAL=1`, a private
  Cargo home. The stock mode links with the system linker.
- `cold.csv` and `units.csv` come from one run, `phases.csv` and
  `frontend.csv` from a second one, `workspace.csv` from a third.
- The prepared rows use the installation of T47.2 and the same conditions.
- The `threads-*.csv` files are from T47.3, each with the versions named beside
  it. The sections before and after that one were measured without it.
- The machine runs an antivirus that checks files when they are opened. The
  first open of each of 1,598 newly cloned small files took 2.8 ms at a
  time, the next ones almost nothing. This slows every mode, and it was
  left on.
