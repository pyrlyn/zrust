---
title: "T55: what makes a cold start grow with the project"
tags:
  - zrust
  - research
---

# T55: what makes a cold start grow with the project

The analysis behind [T55](../../../plan/T55/task.md). It builds on [T47](../t47/results.md) and on T52
([pull request 110](https://github.com/pyrlyn/zrust/pull/110), not merged when this was written). All times are seconds.

## The answer

- **With nothing compiled anywhere, no design makes the time independent of project size.** Every crate has to be
  parsed, expanded and resolved, proc macros have to be compiled before they run, and a crate waits for the interfaces
  below it. For rust-analyzer the frontend alone takes 14 s.
- **With stored results of the crates that did not change, a few seconds at any size is reachable**, also in an empty
  target and a new checkout. The work left is the edited crate, the crates whose inputs really changed, and the
  program.
- Today that second case is fast for rust-analyzer only when the edit is in the top package and nothing else differs.
  Five costs still grow with the project. The largest is that dependents are compiled again when nothing they use has
  changed.

## Where the time goes in rust-analyzer

240 compilations, medians. The T52 column is its quieter series.

| In place before the build | Compilations | Main (T47.3) | With T52 |
| --- | ---: | ---: | ---: |
| Downloaded sources only | 240 | 23.84 | 20.14 |
| Third-party packages | 36 | 17.26 | 14.05 |
| Every package but the edited top one | 2 | 4.35 | 3.11, and 2.96 alone |

- **From sources** the time is the chain of crates, not code generation. `cargo check` with 8 threads takes 14.10 s
  from nothing and 9.06 s with third-party units in place. In one profiled T52 build of 21 s, 13 to 23
  units run at once in the first 5 s, and from the tenth second on 8 at most and often 1 to 4, on 16 cores.
- If checking function bodies and generating code cost nothing, the chain would still hold 5.2 s of expansion (3.6),
  name resolution (0.7) and metadata (0.9). That is a sum over one instrumented build, so an estimate. Checking of
  signatures comes on top, and a longer chain adds to it.
- **In the best case** (about 3.1 s with T52): the edited library 1.56, Cargo 0.47, the program 0.45, putting the set in
  place 0.42, launch to answer 0.22.

## How each cost grows

Generated workspaces, main at `728b560`, [rows](scaling.csv). Every library has 60 public functions and one private
one, and the program calls one function of each library. `Wide` has two levels, in `deep` each crate depends on the one
before. Medians of three runs, of five for the launch, and single runs from sources.

| | Wide 50 | Wide 200 | Wide 800 | Deep 50 | Deep 200 |
| --- | ---: | ---: | ---: | ---: | ---: |
| From sources | 1.70 | 6.52 | 24.72 | 4.94 | 22.44 |
| Private body edit in the bottom crate, in place | 0.93 | 2.63 | **10.83** | 3.32 | **16.70** |
| &nbsp;&nbsp; crates Cargo reported compiling | 40 | 152 | 602 | 51 | 201 |
| Prepared set, empty target, edited program | 0.19 | 0.45 | 1.44 | 0.20 | 0.47 |
| &nbsp;&nbsp; of it putting the set in place | 0.04 | 0.12 | 0.51 | 0.04 | 0.12 |
| Nothing changed: Cargo alone | 0.08 | 0.14 | 0.41 | 0.06 | 0.13 |
| Launch of the program | 0.03 | 0.07 | 0.23 | 0.03 | 0.06 |

These crates are small and alike, and the machine was shared (load 10 to 18). Read the growth, not the absolute times.
The program itself grows with the number of libraries here, which adds to the prepared row.

| Cost | Grows with | Why |
| --- | --- | --- |
| Dependents of an edited crate | crates above it | Cargo compiles them again whenever the crate below was compiled |
| A missed set | the whole project | one key covers `Cargo.lock`, the workspace path, flags and environment, so one changed dependency or another checkout loses every unit |
| Putting a set in place | files | every file is opened, placed and hashed |
| Cargo's check that all is fresh | units | one fingerprint at a time, contents hashed |
| Launch | objects and symbols | the runner links the whole program again at each start |

## Dependents can be left alone

Checked with the pinned nightly-2026-11-24 outside ZRust:

1. This rustc computes a library's crate hash from the encoded metadata (`-Zmetadata-crate-hash`, on by default,
   `rustc_metadata/src/rmeta/encoder.rs`).
2. After an edit of a private function's body that keeps the file's length, the metadata differs in 32 bytes: 16 are
   the MD5 of the source file, 16 the crate hash that follows from it. **Nothing a dependent compiles from changed.**
3. With `a <- b <- main` and such an edit in `a`, the new `a` was given the old crate hash and `b` was not compiled
   again. rustc accepted it, and the program printed the new result through both paths. Without the old hash rustc
   refuses with E0460.

What this does not settle:

- **An edit that adds a line changes more**: 689 bytes of 27,717 when the private function is last in the file and
  18,817 of 27,719 when it is first (compared byte by byte, so bytes that only moved count too). Positions are part of the metadata. Some are needed above (line tables and
  panic locations of generic and inlined functions), others only in messages. The two have to be told apart.
- T52 moves the list of compiled generic functions out of the metadata and relies on Cargo compiling the crates above
  again. Under a cutoff that list has to count as part of the interface.
- Cargo still starts a compiler process for every dependent. A chain of 200 could spend seconds on that alone, so it
  has to be measured.

## What would make it independent of size

| Change | Cost it removes | Evidence |
| --- | --- | --- |
| Dependents keyed by what they read of a dependency | recompiled dependents | prototype above, 10.83 and 16.70 s rows |
| A store by crate instead of by set, filled by every build | missed sets, `prepare` | designed in [FRONTEND_CACHE.md](../../FRONTEND_CACHE.md), steps 2 and 3, not built |
| One snapshot of an unchanged graph, checked when it is stored | placing, Cargo's check | 0.92 of 1.44 s at 800 crates |
| A stored link of the crates that did not change | launch | 0.23 s at 800 crates |
| Bodies checked and compiled after the metadata or on demand | part of a build with nothing stored | T52: at most 1.8 s of the workspace chain for borrow checking, 1.3 s for code |

The last row helps only where no stored result exists, and it leaves that case dependent on size. Faster code
generation changes neither case much.

An edit of a widely used interface stays proportional to the crates that use it. That is real work and not overhead.
