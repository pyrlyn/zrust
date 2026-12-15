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
