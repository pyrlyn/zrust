---
title: "T57. A cold build through the first correct rust-analyzer answer"
tags:
  - zrust
  - research
---

# A cold build through the first correct rust-analyzer answer

See the [monitored follow-up](recheck/results.md) for new paired results and the decision on defaults.

**Initial decision on 2026-12-19.** Keep both experiments off. Neither won consistently on the cold end-to-end metric.
The Mac was busy during parts of the trials. The numbers below describe the runs and cannot establish a speedup.
No release settings change.

## Baseline and protocol

Local main advanced from `de289ac14c9ed027808b332f5b30901c631ead0a` to
`caa205cc86942d87a6fd0f23d77e49ce931b2b69` before both experiments. The T57 implementation
is `53ce6c2ef6d6bb8ddedd6ebf899a70ab2bc3c6f5`. At intake both related PRs were open drafts.

| PR | Base | Head |
|---|---|---|
| [#125](https://github.com/pyrlyn/zrust/pull/125) | `6fb28f9c1b8523df9b73ac9c034ec6dfde7abe8a` | `e57f9abb0b783ce2f6dc267c168094d8915fb524` |
| [#117](https://github.com/pyrlyn/zrust/pull/117) | `de289ac14c9ed027808b332f5b30901c631ead0a` | `6c6b6d4f678531957449e9aafc63c2c2afc4a529` |

Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1 arm64. Zig 0.17.1, LLVM 22.1.8 for building the compiler,
Rust nightly-2026-11-24 (`20fe935d50367c0ff8872c2ebfa050c5c99d9201`).
[The pinned server](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea)
comes from a checked git archive. The version suffix in the CSV can include the enclosing checkout's short SHA.
The input pin comes from the archive check. Each run independently checks the server's version token, including
a marker changed in the source, via `initialize`.

The harness extends [the cold benchmark](../cold-start.md) and the existing Vim probe. Each pair rotates
AB, BA. A (`current`) and B (`jit`) use separate native installations, workspaces and targets.
Both run `zrust cargo build --offline --locked -j16 -p rust-analyzer --bin rust-analyzer` in strict dev
mode with `CARGO_INCREMENTAL=1` and `ZRUST_INCREMENTAL=always`. A private Cargo home supplies downloaded sources.
Every `sources` trial gets a new checkout and empty target. No prepared set, incremental input, external object
cache or prebuilt project dependencies. The installed compiler and standard library and OS file cache remain.
No-op, body and API are consecutive edits in that same target. The body changes the version formatter. The API
adds a public item in `ide-ssr` and uses it in the server version. The prepared row starts in another fresh target
and installs a set with libraries and a prior session.

- Build elapsed runs through Cargo exit. The in-place edit timer includes writing the edit. Cold checkout and
  marker setup are outside the build timer.
- Server elapsed starts immediately before Vim's `job_start` and ends after validating `textDocument/documentSymbol`.
  Vim replaces `fn old_on_disk() {}` in memory, sends `didOpen` and requires exactly the new name and
  `SymbolKind.Function` (12). A no-op must still return the preceding version. The probe uses a one-file project,
  check-on-save off and no sysroot. It measures first useful syntax service, excluding full workspace indexing.
- Total is a direct wall clock through receipt of the validated answer, including launcher discovery and Vim startup.
  Shutdown and exit are checked outside it. Medians of parts need not add up to the median total.

## Where a change could matter

I replayed the saved strict and nightly Cargo timings with the
[#125 edge analysis](https://github.com/pyrlyn/zrust/blob/e57f9abb0b783ce2f6dc267c168094d8915fb524/scripts/bench_cold.py).
It follows the last observed unblocking edge backwards from the last finisher. Cargo's frontend end estimates
metadata availability. A full edge waits for artifacts. Rounding and scheduler gaps limit precision.
The saved strict chain contains 20 metadata and five full edges. The last two illustrate the difference.

| Profile | Final library starts | Metadata available | Artifacts complete | Binary starts | Binary duration |
|---|---:|---:|---:|---:|---:|
| [Saved strict](jit-edges.csv) | 15.10 | 16.79 | 18.35 | 18.35 | 0.56 |
| [Saved nightly](nightly-edges.csv) | 27.64 | 31.34 | 33.18 | 33.19 | 1.28 |
| [Separate current trace](trace-edges.csv) | 19.52 | 21.47 | 23.45 | 23.45 | 0.88 |

In saved strict, `ide` started at 14.09, released metadata at 15.10 and finished at 16.56. Its final
1.46 s ran alongside the server library. The latter really did block the binary for its whole 3.25 s.
The post-metadata wait was 1.56 s. Even perfect pipelining cannot recover more than the overlapping portion of
the 0.56 s binary, which still needs completed link inputs. In the new trace `hir-ty` ran from 12.23 to 21.40
but released `hir-ide` at 14.83. Charging its whole duration to the chain would overstate the opportunity.

### Phase evidence

One instrumented run, outside all pairs. [Raw Rust passes](trace/rustc.csv), [phase summary](trace/passes.csv),
[object intervals](trace/intervals.csv), [linker](trace/link.txt) and [audit](trace/trace.json) use different
scopes. The 3.859 s library rustc process sits inside the 3.93 s Cargo unit. Expansion took 0.451 s, the
coherence, type and MIR checks took 1.401 s and metadata generation took 0.084 s. These are selected passes.
The Cargo interval to metadata was 1.95 s.

The 1.642 s `codegen_crate` includes 0.709 s of collection and partitioning. Its residual 0.933 s includes work
in the shim and backend. The native worker's own elapsed was 0.40 s. The following seconds are unions of
intervals for each operation. Different workers can be packing and writing at the same time. Only the final
column measures the union across all three stages.

| Unit | Objects | Bytes | Native lowering | Mach-O packing | File write | Any of these |
|---|---:|---:|---:|---:|---:|---:|
| hir-ty | 256 | 111062784 | 1.491 | 0.101 | 0.140 | 1.732 |
| ide-assists | 256 | 44108744 | 0.205 | 0.039 | 0.153 | 0.235 |
| ide | 256 | 22314192 | 0.309 | 0.018 | 0.148 | 0.476 |
| rust-analyzer library | 256 | 60153696 | 0.179 | 0.048 | 0.383 | 0.391 |
| rust-analyzer binary | 132 | 2993400 | 0.011 | 0.003 | 0.008 | 0.012 |

The library's dependency graph serialization was 0.107 s, finishing codegen 0.097 s, archive creation
0.061 s. The binary's `run_linker` took 0.301 s to create the launcher, manifest and retained files.
`zrust-jit-ld` normally hard-links objects and copies on failure. Actual native linking runs inside server
startup before Rust main. `linkProgram` took 119.507 ms (inputs 19.227, archives 34.522, dynamic resolution
4.357, finish 61.400). This is already within the traced 390.591 ms to initialize. The request then took
2.987 ms. The remaining initialization includes OS and runtime work and cannot all be attributed to the server.

## Ranking and falsification

| Rank | Cause and expected user impact | Evidence and risk | What would reject it |
|---|---|---|---|
| 1 | Too many simultaneous frontend threads can delay metadata across the early dependency wave. Earlier releases could advance much of the graph. | Cargo has 16 jobs, each cold native target can ask for eight threads. Medium potential, low implementation risk, a large dependency may slow down. | Limit non-incremental library jobs to two and compare fresh builds to checked reply. Reject if the direction changes across pairs. |
| 2 | The executable's small CGUs incur individual retention and launch costs on a serial edge. | 132 objects for about 3 MB. Medium potential, moderate incremental invalidation risk. | Force 16 only for eligible incremental debug binaries. Require less wall time through the reply and no body/API loss. |
| 3 | Writing library objects then reading them into the archive can delay binary release. | Strong evidence for a full edge, limited exclusive time. Bypassing files risks incremental and debug artifacts. | Compare unions and archive time against the tail. Even removing the entire measured object interval would leave most of the library time. A future in-memory test must still produce identical archives. |
| 4 | Repeated compiler startup probes or reading backend images could delay many small units. | The driver already resolves the pinned compiler. Four metadata probes, 240 live compiles. The shim streams the image for identity. Skipping content checks risks stale output. | Measure repeated identity reads on the critical chain with the existing `identity_cost` test. Reject reuse if per-process cost is hidden or same-path replacement goes undetected. |
| 5 | Eager project work before a syntax answer could delay readiness. | Request time is a few ms and linking already accounts for part of initialization. Low ceiling here, risk of stale answers on real projects. | Compare initialize and reply timestamps with a workspace probe and the existing minimal settings. Require unchanged version, unsaved symbol and later workspace readiness. |

## Paired observations

Seconds, median [minimum, maximum]. All samples retained. No trace flags in pairs. No two benchmark jobs
were run together. External use fluctuated. The three-second monitor sampled processes outside the benchmark
process group. One core is 100%. The largest single outside process reached 537% in the jobs trial.
A concurrent external compiler reached 581% during the binary trial. The fourth baseline includes that
interference. The background observations are approximate, with names removed. A paused prepared-set setup is
outside all paired intervals. Its recorded 209.514 s includes the pause and is unsuitable for cost comparison.

| Experiment | Pairs | Cold build A → B | Ready server A → B | Total A → B | Lower total in B |
|---|---:|---|---|---|---:|
| Two dependency threads | 3 | 21.733 [21.293,22.912] → 20.947 [20.739,23.023] | 0.211 [0.211,0.412] → 0.213 [0.204,0.502] | 21.959 [21.520,23.340] → 21.167 [20.978,23.599] | 2/3 |
| Sixteen binary CGUs | 4 | 21.787 [20.526,22.851] → 21.182 [20.474,23.608] | 0.211 [0.207,0.491] → 0.213 [0.203,0.644] | 22.176 [20.756,23.111] → 21.439 [20.695,24.309] | 2/4 |

Only the binary experiment went on to the remaining scenarios. The thread experiment was screened on cold
builds alone. Explicit thread settings, binary layout overrides, tests and response files remain outside the
respective overrides. Binary layouts get separate target namespaces.

| Binary experiment, four pairs | Build A → B | Server A → B | Total A → B |
|---|---|---|---|
| No change | 0.337 → 0.349 | 0.204 → 0.204 | 0.558 [0.541,0.938] → 0.572 [0.526,0.602] |
| Body | 2.607 → 2.357 | 0.209 → 0.205 | 2.833 [2.636,4.691] → 2.577 [2.530,2.650] |
| API | 3.271 → 3.169 | 0.210 → 0.202 | 3.490 [3.409,4.366] → 3.391 [3.275,3.584] |
| Prepared libraries + session | 3.104 → 2.709 | 0.210 → 0.205 | 3.334 [3.130,4.887] → 2.930 [2.857,3.103] |

Cold target medians counting each inode once were 2548081940 → 2547956962 bytes (threads) and
2548072616 → 2547736314 bytes (binary). The [prepared sets](bin16/prepared.csv) were 972111385 → 971788902 bytes.
The smaller object count is reproducible. The end-to-end effect is unresolved. Keep the second experiment as
the first one to repeat on a quiet host.

### Data and strictness

- [Threads raw](jobs/answers.csv), [summary](jobs/summary.csv), [CPU](jobs/load.csv), [tools](jobs/tools.sha256), [imports](jobs/artifacts.txt).
- [Binary raw](bin16/answers.csv), [summary](bin16/summary.csv), [CPU](bin16/load.csv), [tools](bin16/tools.sha256), [imports](bin16/artifacts.txt).
- [Trace tools](trace/tools.sha256) and [imports before wrapping](trace/artifacts.txt). The measured installations
  were built from the working tree on the stated base. The first contained only the thread trial, the second
  also contained the binary trial with just that flag on. Object tracing was added after those builds. Final
  harness checks additionally reject any cold hits and verify the kind in Python as well as Vim. Vim checked it
  in every trial. The saved hashes identify the actual binaries.

Every cold row has 240 successful live compiler audits. Native units equal all units, 6335 in both thread arms
and 6335 → 6219 in the binary trial. Cache, incremental hits and all five LLVM counters are zero on cold rows.
Warm rows permit full incremental reuse. The isolated installations omit the LLVM provider. `otool -L` and
`nm -u` show only libSystem and no LLVM or ORC imports in the native generator, runner and launcher writer.
There is no separate ORC counter. This concerns the ZRust backend, excluding rustc's internal libraries.

## Reproduce

The commands below need the T57 tools: `scripts/bench_answer.py`, `scripts/bench_quiet.py`, the `bench-answer` and `bench-quiet` tasks, and the trace and `ZRUST_TRY_*` switches in the driver. They were not merged into `main` (neither switch justified it), so check out commit [`b7f08e3`](https://github.com/pyrlyn/zrust/tree/b7f08e318e290ff8ce7c64c722b803b49d6ce610) (pull request #129) to run them.

Build a clean checkout of the stated main SHA first using `mise install` and
`mise run build -- -Doptimize=ReleaseFast -j4`. Set `BASE` to its absolute `zig-out` path. This optimization
setting builds the compiler itself. Use a separate checkout for T57, a clean pinned `RA` checkout and a new
`HOME_RA` directory for downloaded Cargo sources.

```sh
mise install
mise run build -- -Doptimize=ReleaseFast -j4
CARGO_HOME="$HOME_RA" cargo +nightly-2026-11-24 fetch --locked --target aarch64-apple-darwin --manifest-path "$RA/Cargo.toml"
mise run test-bench-cargo
mise run build -- -Doptimize=ReleaseFast test-driver test-jit-link -j3 --summary all
mise run bench-answer -- --checkout "$RA" --base "$BASE" --home "$HOME_RA" --out .zig-cache/jobs-run --experiment ZRUST_TRY_DEP_JOBS --rounds 3 --cold-only
mise run bench-answer -- --checkout "$RA" --base "$BASE" --home "$HOME_RA" --out .zig-cache/bin-run --experiment ZRUST_TRY_BIN_UNITS --rounds 4
mise run bench-answer -- --checkout "$RA" --base "$BASE" --home "$HOME_RA" --out .zig-cache/trace-run --trace
```

Use new output directories for every run. To replay the three edge chains, extract the pinned script
with `git show e57f9abb0b783ce2f6dc267c168094d8915fb524:scripts/bench_cold.py > .zig-cache/pr125.py`
after fetching that PR. With `scripts` and `.zig-cache` on the Python import path, call
`pr125.critical_edges(pr125.critical_path(data))` for each of [strict](jit-units.json),
[nightly](nightly-units.json) and [current](trace-units.json), loading the file as JSON. Each edge CSV also
includes the producer start plus its frontend section end, even for full edges. The saved HTML extracts
were checked against their original UNIT_DATA arrays. Tests passed for 41 benchmark cases and 27 Zig cases.
The final probe also passed against the built trace launcher.
