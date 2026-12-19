---
title: "How builds grow with the number of crates"
tags:
  - zrust
  - research
---

# How builds grow with the number of crates

For the opt-in direct-dependent prototype, see [T58 measurements and limitations](t58/results.md).

Run on Apple Silicon with nothing else that loads the machine.

```sh
mise install
mise run build
mise run bench-growth -- --prefix "$PWD/zig-out" --out "$NEW_DIR" --rounds 10
```

`--base` adds a second ZRust installation to the rotation. `--shapes wide:50,deep:200` picks other sizes. The default
five take about 35 minutes for ten rounds and need 5 GB.

## The workspaces

They are generated. Every library has 60 public functions and a private one that all of them call, and the program
calls one function of each library.

- `wide`: a quarter of the libraries use no other. Each of the rest uses the first library and at most one more of
  that quarter.
- `deep`: one chain, each library uses the one before it.

The edited library is the first one, `c0`. In `wide` three quarters of the project use it, in `deep` all of it.

## The rows

One round runs all of them in this order, and the workspaces take turns.

| Scenario | Starts from | Edit |
| --- | --- | --- |
| `sources` | An empty target | None |
| `noop` | The target of the row before | None |
| `program` | The same | The program |
| `body` | The same | The private function of `c0`, at the same length |
| `line` | The same | The same function, with a line more. It is the first in the file, so every position below moves |
| `stored-program`, `stored-body`, `stored-line` | A new checkout, an empty target and a [prepared set](../CARGO_SETS.md) of the unedited one | As above |

- `total` is the column to compare: `build`, the locked offline Cargo build, and `launch`, the first run of the new
  program until it exits. All times are seconds.
- `relaunch` is the median of three more runs. The first one pays macOS about 0.07 s at any size.
- `rustc` counts the packages Cargo reported compiling. Each has one compiler process, and today each process runs
  rustc.
- `install` is the part of `build` that puts the set in place. `target` is the size of the target directory.
- **The program has to print the right number.** It is computed apart from the build, and it changes when any library
  keeps a copy of the old private function. A dependent that was left alone by mistake fails the run.
- Every code generator process in the log has to be native, with zero for each LLVM counter.

`prepared.csv` has the time, files and bytes of each set, `summary.csv` the medians and p95 (nearest rank).

The first measured rows: [T55, stage 1](t55/results.md).
