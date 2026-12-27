---
title: "Cold starts through a checked editor response"
tags:
  - zrust
  - research
---

# Cold starts through a checked editor response

Run on Apple Silicon. Keep a clean checkout of rust-analyzer at
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` (2026-12-07).

```sh
mise install
mise run build
export CARGO_HOME=/absolute/path/to/private-cargo-home
cargo +nightly-2026-11-24 fetch --locked --target aarch64-apple-darwin --manifest-path "$RA/Cargo.toml"
mise run bench-cold -- --checkout "$RA" --prefix "$PWD/zig-out" --out "$NEW_DIR" --rounds 20 --bound 5 --workspace 5
```

`--base` adds a second ZRust installation to the rotation. `--bound` and
`--workspace` are optional and take about 7 and 25 minutes at five rounds.
`--jobs` sets Cargo's `-j` (16 in the procedure above). `--forge` names a
verified [Forge v0.2.4](https://github.com/0xtlt/forge/releases/tag/v0.2.4)
tree and adds `forge` and stock stable to the rotation for scenarios that
are not prepared sets. Forge is invoked with `--no-store`, `FORGE_POWER=max`
and `FORGE_SCHEDULER=0`, so the comparison is the backend on an empty target,
not Forge's store or its default of leaving cores free. A same-host run is
[T74](t74/results.md). A later same-suite run of deferred MIR checking and
incremental `auto` on an M4 Pro host is [cold-frontend](cold-frontend/results.md).

`--scenarios` picks what a build may find in place. None of them stands in
for another:

| Scenario | In place before the build | Compiled |
| --- | --- | --- |
| `sources` (default) | Downloaded sources of the dependencies | Everything |
| `external` | A [prepared set](../CARGO_SETS.md) of the third-party packages | The whole workspace |
| `crates` | A prepared set of every package but the edited one, with the program | The edited library and the program |
| `hir-ty` | The set of `crates` | `hir-ty` after an edit of a private function at the same length, what depends on it, and the program |
| `hir-ty-line` | The same | The same with a line more, which moves the rest of the file |
| `dependency` | The same, if the build still finds it | What a changed `ena` costs. `hir-ty` alone uses it, and `Cargo.lock` changes |
| `ready` | The target of the `crates` row before it, with the same edit | Nothing. A control, not a cold build |

The prepared scenarios exist for ZRust modes only. Their sets are made once,
from the checkout before any edit, and `prepared.csv` has what that took.

## What a row is

Each row but a control starts in a fresh copy of the sources with an empty
target. In `sources` the dependencies are downloaded, and nothing of the
project or of its dependencies is compiled. The modes and scenarios take
turns and swap places every round. All times are seconds.

- `build` is the locked offline Cargo build, from its start to its exit.
  It includes `install`, the time to put a prepared set in place and check
  every file of it.
- `init` is the launch of the new server through its initialize response.
- `request` is opening a document and checking its symbol.
- `total` runs from the start of Cargo to the checked response of a fresh
  Vim, and is the column to compare. The server has to report the version
  written into the sources for that row.
- The remaining columns count compiler calls and backend work as in
  [strict-lsp.md](strict-lsp.md). The `llvm_*` columns are about ZRust's
  backend. The LLVM inside the stock rustc still builds proc macros and
  build scripts, and is not counted by them.

The median averages the two middle values. The p95 is the nearest rank.
The summary refuses rows where a scenario or mode misses a round or repeats
one; see [rows that do not count](strict-lsp.md#rows-that-do-not-count).

## The other files

- `units.csv` is Cargo's own `--timings` report of one more build by mode,
  which is not among the rows. The log prints the critical path.
- `--keep-timings` (with `sources`) also retains each mode's original
  `timings/<mode>/cargo-timing.html`, the unchanged embedded JSON in
  `unit-data.json`, and `critical-edges.json` before deleting the build
  directory. It does not add a build or include the extra profiling builds
  in the timed rows. The JSON describes Cargo's recorded **unblocking**
  edges, not all prerequisites. A `full` edge uses producer completion.
  An `rmeta` edge uses Cargo's frontend end as a proxy for metadata
  readiness, not an exact compiler publication timestamp. See the
  [pinned Cargo timing implementation](https://github.com/rust-lang/cargo/blob/ae8f06eb41b8c4a534d0f280f1b9d287f45ead73/src/compiler/timings/report.rs#L412-L428).
  `scheduler_slack_s` is the nonnegative observed release-to-start gap, not
  attributed scheduler time or proof of jobserver delay. If the dependent
  starts before the reported milestone, `release_overlap_s` records that
  difference. Cargo's centisecond rounding can produce small such gaps.
  `execution_overlap_s` measures the intersection of the unit
  lifetimes. Missing or invalid frontend timing leaves the milestone and
  release gap null. Path selection still ranks that edge conservatively by
  producer completion.
- `phases.csv` sums rustc's passes by the part of the graph they belong to,
  from one instrumented build by mode and scenario. They are sums over
  parallel processes, so they show where work is, not what the wall time
  would lose.
- `prepared.csv` has the time, files and bytes of each prepared set.
- `frontend.csv` times `cargo check` with one and with eight frontend
  threads: from nothing, with every unit from outside the workspace in
  place, and with every unit but those of the edited package. Nothing is
  generated or linked except the host tools, so a build that runs this frontend over the same crates cannot be faster.
- `workspace.csv` times the first definition across two files of the
  rust-analyzer workspace itself, and the server's report that it is ready.
  `deferred` turns off cache priming, proc macros and build scripts in the
  server. These times start at the launch of the server, after the build.

The last measured ZRust-vs-ZRust change is T52, with metadata that does not wait for the functions and sessions in the prepared set:
[results and raw rows](t52/results.md). The last same-host comparison with Forge is [T74](t74/results.md).
