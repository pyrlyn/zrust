---
title: "T52: less work before the first answer"
tags:
  - zrust
  - research
---

# T52: less work before the first answer

Debug builds of rust-analyzer through ZJIT alone, from the start of Cargo to the first checked answer of the server.
The near goal was under 3 s with ready dependencies, the far one under 3 s from sources.

| In place before the build | Rounds | Before p50 / p95 | After p50 / p95 | Faster in | Under 3 s |
| --- | ---: | ---: | ---: | ---: | --- |
| Sources of the dependencies | 10 | 26.19 / 32.67 | **24.66** / 47.18 | 7 | no |
| Third-party packages | 10 | 21.36 / 39.82 | **16.41** / 23.02 | 10 | no |
| Every package but the edited one, in the rotation | 10 | 4.60 / 6.02 | **3.65** / 9.57 | 8 | no |
| The same alone, on a quieter machine | 15 | 4.33 / 5.91 | **2.96** / 3.36 | 15 | at the median, not at the p95 |
| The same alone, as merged, against main at `728b560` | 10 | 4.35 / 5.04 | **3.11** / 3.26 | 10 | no |
| Edit of a function body, in place | 10 | 2.65 / 8.94 | 2.69 / 4.67 | 5 | yes, as before |
| Edit of an API two crates below, in place | 10 | 3.66 / 5.46 | 3.49 / 5.46 | 6 | no |

**The near goal is on the line, not reached for good.** With ready dependencies the gain is 1.1 to 1.4 s in every series,
but the median is 2.96 s in one and 3.11 s in the next, and 15 of the 25 rows measured alone are under 3 s.

Rotating order, [raw rows](rows.csv). The fourth row is [a series of its own](ready.csv), run after the rotation because
that one was disturbed. The fifth is [the rebased branch](ready-rebased.csv), after T49, T53 and T54 had reached main.
`Before` is main at `4ec15af` in all the others, `After` the code of this change. The p95 of 10 or 15 rows is the slowest
one, so it shows the load of the machine more than the build. Every row compiles natively all the units it compiles and
has zero in every counter of the LLVM backend. The answer is a document symbol that carries a mark of the edit of that
very row.

Other sessions were building on the same machine during `rows.csv`. An earlier series of ten rounds had it more to
itself ([raw rows](rows-quiet.csv)). Its `After` lacks only the reading of the lists on all threads:

| In place before the build | Before p50 / p95 | After p50 / p95 | Faster in | Median gain of a round, this series and the one above |
| --- | ---: | ---: | ---: | ---: |
| Sources of the dependencies | 22.81 / 29.17 | **20.14** / 26.49 | 10 | 2.80 and 2.93 |
| Third-party packages | 16.37 / 20.39 | **14.05** / 18.83 | 9 | 2.22 and 3.71 |
| Every package but the edited one | 4.30 / 5.21 | **3.11** / 4.23 | 10 | 1.14 and 1.17 |
| Edit of a function body | 2.42 / 3.15 | 2.47 / 2.62 | 4 | none |
| Edit of an API | 3.30 / 3.48 | 3.13 / 3.36 | 8 | 0.13 and 0.15 |
| The API edit taken back | 3.23 / 3.38 | 3.10 / 3.22 | 8 | 0.14 and 0.05 |

In the rotation this scenario comes after builds of the whole workspace, and putting its set in place then takes 0.7 s
instead of 0.4.

**Rows that start from stored artifacts are not cold builds.** The first row of each table compiles everything from
downloaded sources into an empty target.

## What changed

1. **A library's metadata leaves before its functions are collected.** The list of generic functions a library has
   compiled was the only part of the metadata that needed the collection. It now follows in a file of its own, and
   the crates above wait for it only where they need it ([how](../../ZJIT.md)). The same functions are compiled in
   the same crates as before.
2. **A prepared set keeps rustc's incremental session of the package the build makes a program of**
   ([what is in a set](../../CARGO_SETS.md)). A clean checkout with an edit in that package compiles 3 units where it
   compiled 388.

What it costs:

| | Before | After |
| --- | ---: | ---: |
| Set with every package but the edited one, MB | 751 | 971 |
| Making that set, s | 25.9 | 25.1 |
| Putting it in place, s | 0.30 to 0.42 | 0.42 to 0.75 |
| Largest process of a build from sources, MB | 2,012 | 1,998 |
| Largest process with that set in place, MB | 1,404 | 748 |
| Target directory of a build from sources, MB | 3,094 | 3,081 |

## The chain of a build from sources

Cargo's timings give the chain of crates that ends last ([the units](units.csv)), and `-Ztime-passes` the passes of
each ([the chain](chain.csv), [all crates by kind](phases.csv)). Summed over the chain of 25 compilations, one build
each:

| Pass | Before, s | After, s |
| --- | ---: | ---: |
| Analysis: type checking, borrow checking, lints | 9.2 | 11.2 |
| Code generation | 8.3 | 14.5 |
| Collection of functions | 5.8, **before the metadata** | 9.2, after it |
| Macro expansion | 3.6 | 3.8 |
| Metadata itself | 0.9 | 0.9 |
| Name resolution | 0.7 | 0.7 |

The sums are longer than the build, since a crate above starts at the metadata of the one below. More of the crates now
run side by side, so each takes longer, and the collection includes the wait for the lists of the crates below. In the
part of the chain that is the workspace, from `stdx` to `rust_analyzer`, the collection was the longest single pass
before the metadata: 4.8 s, against 3.0 s of type checking, 2.3 s of macro expansion and 1.8 s of MIR checking. So that
was the experiment. It ran in three forms:

| Form | Rounds | Result at the median |
| --- | ---: | --- |
| No list at all | 3 | From sources 28.37 to 23.85 s, but 7,381 units for 6,335 and a target 22 % larger |
| The list in a file of its own | 10 | The units and the size of before, the quiet series above |
| The same, read on all threads | 8 | 2.91 to 2.79 s with every package but the edited one in place, faster in all rounds |

The first form was dropped: every crate compiled its own copies, and the build with all but one package in place went
from 4.82 to 5.25 s.

What is left before the metadata is source analysis. The collection now runs beside the next crate, so the chain is
made of macro expansion and type and borrow checking.

### Analysis on demand

Not built. The smallest prototype that could show a gain, for a library under strict debug only:

1. The shim already replaces rustc's queries. It would replace `required_analysis` with rustc's own list without the
   loop over all bodies at its end (`MIR_checking`), which asks for `check_unsafety`, `mir_borrowck`,
   `check_transmutes`, `check_liveness` and the final MIR of each body.
2. Metadata encoding then asks by itself for the MIR of what other crates can inline or instantiate. Those bodies are
   checked before the metadata, as each needs its borrow check first.
3. The loop over the rest runs at the start of `codegen_crate`, beside the crates above, and ends the compilation
   with the errors it finds.

What stands in the way, to be answered by that prototype:

- `rustc_hir_analysis::check_crate` type checks every body too and has to come before the definitions are frozen,
  since it makes the by-move bodies of coroutines. A crate with such closures would keep the old order.
- The lints run after the analysis in one function that is no query (`full_analysis`). Type checking is
  forced there for every body, so moving only the borrow check gains at most the 1.8 s of `MIR_checking`
  summed over the workspace's chain. Type checking on demand needs the lints after the metadata as well, and for that a
  change in rustc's driver.
- An error in a body appears when crates above have already started. Cargo still fails the build, with more output.

## Functions compiled at their first call

The question was whether the build can end before functions are generated, and each be compiled when it is first
called. `first-calls.patch` puts a trap on the first instruction of every function of a linked program, and records
and removes it when it is hit. **It tests the interception, not a deferred generation**: the code is already there.

- A program of two crates gives the same output with it in 5 of 5 runs: an initializer that runs before `main`, calls
  between crates, through a trait object and through a table of functions, eight threads with thread locals, and a
  panic that unwinds through a destructor. Functions that are only named in a table or a vtable are never hit.
- rust-analyzer answers correctly under it. Up to the first answer it calls **22,257 of 376,497 functions (5.9 %)**,
  and 4,874 of the 44,690 of the edited package's library (10.9 %).

**The obstacle.** A function that nobody has asked for yet can be compiled only by something that has the crate's
types and MIR, which are in rustc's memory and nowhere else. Cargo starts the program's crate when the library's rustc
has ended. So the process would have to report its end to Cargo and stay alive, for every library that is not ready.
The runner would also have to link into a running image: today it registers one unwind table and one
template of thread locals, once. Errors that only compiling a function finds, and what ZJIT refuses, would
appear in the editor instead of the build.

**The upper bound.** With a package compiled for the first time, its library spends 0.69 s in the collection and
0.78 s in code generation, of 3.07 s (timed passes). Less the 10.9 % that the answer needs, at most 1.3 s could be
put off, and part of that would come back at the first request. An incremental session takes 1.2 s off the same
build without a resident process and puts nothing off. With the session in place the collection and generation that
could still be put off are under 0.5 s. No part of this is merged.

The first request takes 3 ms after the server has started, before and after the change, and starting it takes
0.2 s. Nothing was moved from the build into the editor.

## Where the time goes now

With every package but the edited one in place, one build with timed passes, about 3.1 s:

| Part | Seconds |
| --- | ---: |
| Putting the set in place: 2,600 files opened and checked | 0.42 |
| rustc, the edited library | 1.56 |
| &nbsp;&nbsp; of it macro expansion and name resolution | 0.37 |
| &nbsp;&nbsp; of it collection and partitioning | 0.27 |
| &nbsp;&nbsp; of it saving the session, writing and linking the library | 0.33 |
| rustc, the program | 0.45 |
| Cargo: start, fingerprints, waiting between the two | 0.47 |
| Start of the server to the answer | 0.22 |

This build reads the lists one after another still; reading them on all threads took another 0.1 s off.

From sources the time is in the chain of frontends. The whole build spends its processors well except near the end,
where the large crates of the workspace wait for one another.

## The first definition in another file

Counted apart, from the launch of the built server: `rust_analyzer::version()` in `bin/main.rs` to its definition in
`version.rs`, which needs the whole workspace loaded and analysed.

| Ten alternating rounds ([raw rows](workspace.csv)) | Before p50 / p95 | After p50 / p95 |
| --- | ---: | ---: |
| The definition, s | 31.32 / 35.51 | 31.40 / 43.01 |
| The server reports that it is ready, s | 33.38 / 42.41 | 33.42 / 43.79 |

The change does nothing here: this is the unoptimized server at work, not a build. It is also far from the first symbol,
so the first symbol must not be read as a ready editor.

## Conditions

- Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1, a shared machine. Other sessions were building on it, so each row
  waited until the processors were at least 70 % idle for three seconds, at most some minutes (`idle_before`). What
  started during a row is in its time.
- rust-analyzer `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`, its lockfile unchanged, the same SDK and settings on both
  sides: 16 jobs, offline, locked, `CARGO_INCREMENTAL=1`, a private Cargo home, sets in a store of their own.
- rustc nightly-2026-11-24, both sides from `mise run build`.
- `peak_rss_mb` is the largest process of a row.
- `current` in the files is `Before`, `jit` is `After`. The rows of the smaller comparisons in the text are not kept.
- The rows come from the functions of `scripts/bench_cold.py` and `scripts/bench_lsp.py`, in one alternating loop.
