---
title: "T59: processor slots in a cold build"
tags:
  - zrust
  - research
---

# T59: processor slots in a cold build

The question: on an empty target, does a strict debug build of rust-analyzer leave processor slots idle, or make Cargo,
rustc's frontend threads and the code generator's threads compete for them? Each crate's `zrust-codegen` takes its
extra threads from Cargo's jobserver once, when its code generation starts, and keeps that count.

**Answer: neither costs the build anything measurable, so nothing is proposed.**

- Most large crates do start their code generator with one thread and keep it while cores free up: in the traced
  `main` build, `hir_ty`'s runs 3.41 s with its 256 modules on one thread. A prototype that hands such a crate the
  tokens freed meanwhile (`ZRUST_CODEGEN_GROW=1`) cuts that to 1.07 s, and a fixed `ZRUST_CODEGEN_THREADS=16` to 0.64 s.
- That time is off the critical path. The crates above a library start on its metadata, which leaves before its
  functions are collected, so the code generation of every library but the last one overlaps the frontends that follow.
- Where code generation is on the path (`syn` and `serde_derive`, whose whole artifact the next crate needs), it takes
  0.45 to 0.47 and 0.48 s on one thread. In those first seconds every token is taken, so growth finds none, and in the
  traced `grow` build the two ran longer (below). A fixed 16 threads gets 0.21 to 0.30 and 0.25 s, but by
  oversubscribing the cores.
- Over five alternating rounds no setting and not the prototype was faster beyond the spread. The control pair `main`
  and `off` (the same behaviour from two builds) differ by 1.1 s in median, more than any setting moves it.

The prototype stays on the branch `t59-grow-prototype` at `be98faa`, off by default and not proposed. It changes
`shim/src/backend.rs` and `src/codegen_main.zig`, which #131 of another agent now rewrites for streaming, so it would
also conflict.

## Method

Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1, shared with other agents' builds. rustc 1.102.0-nightly
(`nightly-2026-11-24`), Zig 0.17.1. rust-analyzer at `ab4c80c`, `rust-analyzer` binary, strict debug through
`zrust cargo` (`ZRUST_BACKEND=zjit-debug`, `ZRUST_INCREMENTAL=always`, `-j16`), Cargo home filled once with
`cargo fetch --locked` and used offline.

- **Base**: `zig-out` of `main` at `caa205c`. **Candidate**: `zig-out` of `be98faa` (base plus the prototype).
- **Variants**: `main` (base), `grow` (candidate, `ZRUST_CODEGEN_GROW=1`), `off` (candidate without it, the control),
  `cg16` and `cg4` (base, `ZRUST_CODEGEN_THREADS=16` and `4`).
- **Each round** runs every variant in turn, in an order rotated by one each round, in a fresh copy of the sources
  with an empty target directory of its own: a cold build, a build without changes, a body edit in
  `crates/rust-analyzer/src/version.rs`, an API edit in `ide-ssr`. Every step ends with the Vim client of
  `bench_lsp.py` getting a document symbol that carries the edit's mark from the server just built.
- **Every row passed the strict native audit**: zero LLVM loads, compilations, helpers, inspections and version
  queries; 6335 native units in a cold build, 3 after a body edit, 55 after an API edit.
- **Waiting for a quiet machine.** In this series the runner waited only before each round's cold build, until no
  build or benchmark of another agent had run for 20 s and 70 % of the processors were idle; the build without
  changes, the body edit and the API edit followed at once. During each row it sampled the processes once a second
  from the row's first second on, so 19 of the 23 builds without changes, which end sooner, have no sample and an
  empty `foreign`. A row during which another agent's build appeared is kept in the raw data and left out of the
  medians (3 rows). Builds of other sessions are recorded per row in `foreign`. The runner now waits before every
  step and samples each row at its start.

```sh
CARGO_HOME=<filled Cargo home> python3 scripts/bench_slots.py --checkout <rust-analyzer at ab4c80c> \
  --base <zig-out of caa205c> --prefix <zig-out of be98faa> --out <new directory> \
  --variant main=base --variant grow=candidate,ZRUST_CODEGEN_GROW=1 --variant off=candidate \
  --variant cg16=base,ZRUST_CODEGEN_THREADS=16 --variant cg4=base,ZRUST_CODEGEN_THREADS=4 \
  --rounds 5 --steps cold,noop,body,api --trace --hold 20
```

The run stopped during the fifth round, when the desktop app was quit: `main`, `grow` and `cg4` have five rounds,
`off` and `cg16` four. [Raw rows](rows.csv), [settings](meta.json), [code generator of each crate in the traced
builds](codegen-trace.csv).

## Results

Seconds; median [min..max] of the rows kept, from the start of Cargo to its exit.

| Step | `main` | `grow` | `off` | `cg16` | `cg4` |
| --- | ---: | ---: | ---: | ---: | ---: |
| Cold build | 26.79 [22.91..41.12] | 28.34 [21.84..31.77] | 27.91 [19.97..32.89] | 27.57 [23.36..33.10] | 24.64 [20.36..29.36] |
| No change | 0.36 [0.33..2.93] | 0.36 [0.35..0.76] | 0.49 [0.33..1.01] | 0.36 [0.34..1.80] | 0.35 [0.30..1.61] |
| Body edit | 2.57 [2.50..7.12] | 2.76 [2.52..3.25] | 2.68 [2.29..3.24] | 2.60 [2.34..2.89] | 2.39 [2.19..2.95] |
| API edit | 4.39 [3.16..6.50] | 3.60 [3.27..4.26] | 3.14 [3.01..3.87] | 3.25 [3.03..3.86] | 3.34 [2.80..3.77] |
| Rows kept (cold) | 5 | 4 | 4 | 4 | 5 |

Processor time of a cold build: medians of 185.1 to 190.6 s across the variants (188.3 for `main`, 190.6 for `grow`),
rows of 181.4 to 198.7 s. Every cold row recorded some other session's build tool or benchmark in `foreign`, so none of
them had the machine to itself.

**The launch of the server already built**, from Vim's start to the checked answer (`total` minus `build`):

| Step | `main` | `grow` | `off` | `cg16` | `cg4` |
| --- | ---: | ---: | ---: | ---: | ---: |
| After the cold build | 0.394 | 0.440 | 0.430 | 0.372 | 0.454 |
| After a body edit | 0.277 | 0.243 | 0.249 | 0.239 | 0.237 |

Of that, LSP `initialize` is 0.34 to 0.39 s after a cold build and 0.21 to 0.25 s after an edit, and the symbol request
3 ms. None of the variants changes the server, so these differences are the machine's.

An earlier series that also had `-j12`, `-j24` and `ZRUST_FRONTEND_JOBS=4` ran alongside another agent's benchmark,
which the runner did not yet recognise, and is not used: [its rows](rows-overlapped.csv).

## Where the cold build waits

The critical path of the traced `main` build, from Cargo's timings: each unit, the one whose end (`end`) or metadata
(`rmeta`) let it start, and when its metadata was out. Seconds from Cargo's start; this build carried the tracing of
every code generator, so it is slower than the rows above.

| Unit | Start | End | Metadata after | Waited for |
| --- | ---: | ---: | ---: | --- |
| `proc-macro2` build script, compiled | 0.69 | 2.65 | | |
| the same, run | 2.65 | 2.96 | | end |
| `proc-macro2`, `quote` | 2.96 | 3.79 | 0.22, 0.12 | end of the run, metadata |
| `syn` | 3.39 | 5.93 | 1.44 | metadata |
| `serde_derive` | 5.93 | 8.05 | | end of `syn` |
| `serde` | 8.05 | 9.08 | 0.55 | end of `serde_derive` |
| `triomphe`, `salsa`, `stdx`, `parser`, `syntax`, `span`, `tt`, `cfg`, `base-db`, `hir-expand`, `hir-def` | 8.60 | 16.81 | | metadata each |
| `hir-ty` | 15.01 | 27.44 | 2.53 | metadata |
| `hir-ide`, `hir`, `ide-db`, `ide-assists`, `ide` | 17.54 | 29.46 | | metadata each |
| `rust-analyzer` library | 25.76 | 32.90 | 3.80 | metadata |
| `rust-analyzer` binary | 32.90 | 33.84 | | end of the library |

Twenty of the 25 links are metadata, as in the chains of #125. The five ends waited for are those of the build
script and its run, of `syn` (a procedural macro links it), of `serde_derive` and of the final library. Everything a code generator
does in the libraries between them happens beside the path: `hir-ty` ends 10 s after its metadata let `hir-ide` start.

The code generator of the crates that matter, in the traced builds: the rows of [the trace](codegen-trace.csv) with
that `crate` and its most `units`, as seconds from the process's `start` to its `end`, processor seconds (`cpu`) in
brackets where they say more. `threads` as started; `grow` may add more. One traced build per variant, so one sample
each; `syn` is built twice.

| Crate | Modules | `main` threads, s | `grow` threads, s | `cg16` s |
| --- | ---: | --- | --- | ---: |
| `syn` | 16 | 1, 0.47 and 0.45 | 1 of up to 16, 0.89 and 0.81 | 0.30 and 0.21 |
| `serde_derive` | 17 | 1, 0.48 | 1 of up to 16, 0.71 | 0.25 |
| `hir_ty` | 256 | 1, 3.41 (3.21) | 1 of up to 16, 1.07 (3.29) | 0.64 (3.27) |
| `intern` | 108 | 1, 1.29 | 1 of up to 16, 1.38 | 1.57 |
| `rust_analyzer` library | 256 | 15, 0.44 | 13 of up to 16, 0.41 | 0.52 |

In `intern` one module takes nearly all the time, so more threads do not shorten it. The final library already gets
nearly every token. Under `grow`, `syn` and `serde_derive` ran 0.2 to 0.4 s longer for the same processor time; the
single traced build does not say whether that is the prototype or the machine.

## Other points of scheduling looked at

- **Encoding and code generation one after the other.** Under `--jobs-frontend` the shim encodes every unit before
  `zrust-codegen` starts, so a crate on the path (`syn`, `serde_derive`, the final library) pays both in turn. Letting
  them overlap is what #131 of the other agent does, so it is not taken up here.
- **A pause of 0.22 s with no processor time** in the first 16 code generators of every traced build (0.11 s in two
  variants): the first start of a freshly copied `zrust-codegen` binary, which the runner copies for every variant.
  It does not happen in a build run by hand and costs nothing on a machine that keeps its installation.
- **Cargo's `-j` and the frontend's threads.** The only series with `-j12`, `-j24` and `ZRUST_FRONTEND_JOBS=4` is the
  discarded one; the frontend jobs of dependencies are the other agent's experiment (#129), so they were not run again.

## The prototype

With `ZRUST_CODEGEN_GROW=1` the shim passes `--threads-max` beside `--threads`, and after the last module it keeps asking
the jobserver through a helper thread; for each token it writes one byte to `zrust-codegen`'s standard input, which lets
one more module compile at a time. Nothing waits for a token. `zrust-codegen` closes its input once every module has
started, the shim then gives back what it was still asking for, and the tokens it handed on go back when the process
exits. `zig build test` gains a test that runs a crate under a FIFO jobserver with no free token until the code generator
starts and checks that it grew and gave every token back, and two refusals of `--threads-max` without `--stdin` or below
`--threads`.

It shortens the code generator where tokens free up (`hir_ty` above). Where none do (`syn`, `serde_derive`) it gains
nothing, and the one traced build ran them longer. Neither moves the build.

## Not another agent's work

Base `caa205c`, the `main` of the time. The other agent's open drafts were read before this work and again before
publishing:

- #117 (`t55-cutoff@6c6b6d4f6`);
- #125 (`pickme-zrust-cold-critical-edges@e57f9abb0`);
- #127 (`pickme/zrust-manual-release@360648056`);
- #129 (`t57-ra-ready@4249d2b94`);
- #130 (`t58-body-reuse@f803fe917`);
- #131 (`ra-cold-start@c811868a0`);
- #132 (`rebuild-reuse@ead35c17b`);
- #133 (`t61-mir-run@e7ff7169c`);
- #134 (`t62-cargo-mir@c1dd3cd49`).

They cover:

- the profile of rust-analyzer's final library and its link;
- frontend jobs of dependencies and codegen units of binaries;
- streaming the encoded units while they are encoded;
- reuse of dependent crates;
- running MIR.

This branch changes none of their files. It only:

- reads the scripts of `main` (`bench_lsp.py`, `bench_cold.py`);
- adds a runner of its own, `scripts/bench_slots.py`, with its tests;
- adds this note, linked from [From a Rust edit to a Vim symbol result](../strict-lsp.md), not from `docs/Home.md`,
  which #129, #133 and #134 change.

The prototype is another matter. It is on branch `t59-grow-prototype` (`be98faa`) and is not proposed. It changes:

- `shim/src/backend.rs`, which #131, #133 and #134 change; #131 rewrites the same two functions;
- `src/codegen_main.zig`, which #131 changes;
- `build.zig`, which #132 and #133 change.

That, and the absence of a gain, is why it stays a reference branch.
