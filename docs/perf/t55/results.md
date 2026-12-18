---
title: "T55: how long a start takes as the project grows"
tags:
  - zrust
  - research
---

# T55: how long a start takes as the project grows

Measured on an M3 Max with macOS 27.0.1, ZRust at `e51ff64`, ten alternating rounds for each row. Seconds from the start
of Cargo to the first checked answer, p50 / p95. How to run it: [growth.md](../growth.md) and
[cold-start.md](../cold-start.md).

**An 800-crate project with an edited program and stored results takes 2.16 s, a 50-crate one 0.33 s.** The goal is a
difference of at most 0.3 s, and it is 1.83 s. After an edit in the bottom crate the same two take 21.19 and 1.64 s.

## Stage 1: growth

Nothing in ZRust changed for this stage.

| | Wide 50 | Wide 200 | Wide 800 | Deep 50 | Deep 200 |
| --- | ---: | ---: | ---: | ---: | ---: |
| From sources | 2.15 / 2.31 | 7.62 / 9.15 | 29.04 / 32.36 | 5.22 / 5.63 | 21.71 / 22.66 |
| Nothing changed | 0.17 / 0.18 | 0.31 / 0.43 | 1.34 / 1.54 | 0.17 / 0.18 | 0.29 / 0.31 |
| Program edited, in place | 0.30 / 0.33 | 0.48 / 0.51 | 1.35 / 1.46 | 0.30 / 0.34 | 0.49 / 0.52 |
| Program edited, stored results | 0.33 / 0.34 | 0.69 / 1.07 | **2.16** / 2.47 | 0.32 / 0.42 | 0.65 / 0.76 |
| Bottom crate edited, in place | 1.04 / 1.10 | 3.08 / 3.64 | **10.81** / 11.66 | 3.64 / 4.00 | **16.21** / 16.52 |
| &nbsp;&nbsp; with a line more | 1.08 / 1.15 | 3.10 / 3.68 | 11.59 / 12.08 | 3.64 / 3.98 | 16.53 / 17.00 |
| Bottom crate edited, stored results | 1.64 / 1.72 | 5.59 / 5.96 | **21.19** / 24.42 | 4.77 / 4.90 | **21.61** / 22.36 |
| &nbsp;&nbsp; with a line more | 1.58 / 1.71 | 5.45 / 6.19 | 21.45 / 24.18 | 4.77 / 4.96 | 21.51 / 22.97 |
| Crates compiled after the edit of the bottom one | 40 | 152 | 602 | 51 | 201 |
| Putting the set in place (p50, part of the stored rows) | 0.05 | 0.17 | 0.58 | 0.05 | 0.17 |
| Launch, repeated (p50) | 0.03 | 0.07 | 0.25 | 0.03 | 0.07 |

rust-analyzer, from an empty target and the set of the unedited checkout:

| Edit | Compilations | p50 / p95 | Goal |
| --- | ---: | ---: | --- |
| The program's package | 2 | 3.32 / 3.65 | |
| A private body in `hir-ty` | 12 | **9.85** / 11.63 | p95 under 3 |
| The same with a line more | 12 | 9.82 / 10.42 | |
| One third-party dependency (`ena`), which only `hir-ty` uses | 240 | **23.74** / 25.56 | only that crate and what reads its change |

## What it says

- **The analysis holds.** The dependents of an edited crate are the largest cost, the number compiled is the same as
  it found, and a changed dependency loses the whole set: the build names `Cargo.lock` and compiles all 240 units.
- **New: stored results hardly help below an edit.** The chain of 200 takes as long as from sources, and the wide 800
  twice as long as in place. A set keeps no incremental session but the program's
  ([CARGO_SETS.md](../../CARGO_SETS.md)), so every dependent is compiled whole. When dependents are left alone (stage
  2), what remains of this is the edited crate itself.
- **Cargo's check weighs more than the analysis had it.** With nothing changed the wide 800 spends 1.03 s in the build
  (0.41 there), 0.08 s at 50. The goal of 0.3 s cannot be met without stage 4, whatever stages 2 and 3 bring. Load on
  the machine is part of the difference between the two measurements and was not separated.
- A line more costs the same today, because everything above is compiled either way. The two rows are there for
  stage 2, where they should part.

## Limits

- The machine was shared, with a load average of up to 39 during the generated workspaces. Compare rows with each
  other, not with other reports.
- The generated crates are small and alike.
- The program prints the same number when a wrong copy sits in a function it does not call. Stage 2 needs the tests the
  task lists besides these rows.
- The `hir-ty` edits do not show in the server's answer. That `hir-ty` was compiled is known from the compiler calls.
- The changed `ena` is a copy with one unused private function more, put in with `[patch]`. To Cargo it is another
  package, as a new version is.
- rust-analyzer with nothing stored was not measured again: 24.66 s with [T52](../t52/results.md), and the row of the
  changed dependency compiles the same 240 units.

## Files

- `growth.csv`, `growth-summary.csv`, `growth-prepared.csv`: the generated workspaces, 400 rows.
- `rust-analyzer.csv`, `rust-analyzer-prepared.csv`: 40 rows. Each LLVM counter is zero in all of them.
- `scaling.csv`: the earlier rows of the [analysis](analysis.md).
