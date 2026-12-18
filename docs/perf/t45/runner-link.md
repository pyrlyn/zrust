---
title: "T45: the native runner's in-memory link"
tags:
  - zrust
  - research
---

# T45: the native runner's in-memory link

T46 split a rust-analyzer body edit through the first checked LSP answer
([`../t46/results.md`](../t46/results.md)). The largest part ZRust owns was the
runner's in-memory link: 268 ms of 352 ms from start to LSP initialization. The
compiler parts ZRust owns were smaller: 40 ms of ZRMIR streaming and compilation,
37 ms of ZRMIR preparation and 64 ms of `run_linker` including the launcher.
This change shortens the runner's link. The program it builds and the order it
builds it in stay the same.

## What the link did

For rust-analyzer the manifest has 134 objects, 192 archives (552 MiB) and 3
dynamic libraries. The runner loads 5,905 objects (5,771 of them archive
members) with 1.15 million symbols. It indexes 333,778 names defined by the
archives, creates 334,595 globals and lays out 86 MiB of code. One run with
temporary timers (milliseconds):

| Step | Before |
| --- | ---: |
| Open and map the inputs | ~30 |
| Read archive symbol tables, index their names | ~53 |
| Load the archive members that define what is undefined | ~110 |
| Indirections, layout, copy, relocation, unwind, executable code | ~95 |

A profile (`samply`) attributed 20% of the time to rehashing growing tables
(`archive_symbols` and `by_name`). Another 30% went to finding each name's end
and hashing it. These names are read from mapped files.

## The change (`src/jit/link.zig`)

- **Tables sized once.** Archive tables are indexed after every input is known.
  `archive_symbols`, `by_name` and `globals` are reserved for all of them. No
  name is hashed twice because a table grew.
- **Inputs prepared on threads.** Up to 8 threads (`parallel`) open and map
  each input. They parse objects and every Mach-O member of every archive.
  They read archive symbol tables and compute each global's length and hash
  ahead of time. The serial step still adds inputs in manifest order. It still
  loads archive members on demand in the same order. Lookups use prepared hashes
  (`Prehashed`). A global stores its hash, so pending-name lookups do not hash
  again. An input or member that failed preparation is retried serially and
  fails with the old message.
- **Sections placed on threads.** Each loaded section is copied and relocated
  independently. Workers open their own `MAP_JIT` write window. They reread only
  the completed linker tables. If a placement fails, it is placed again on the
  calling thread to report the first error found.

The result does not depend on the number of threads. A test in `src/jit/link.zig`
links the same inputs on 1, 2, 3, 8 and 64 requested threads (8 at most run) and
compares the load order, the code bytes, the program's result and the messages.
It covers two archives that define one name, a missing file, damaged inputs, a
duplicate symbol, an undefined symbol and two sections that cannot be relocated.
Every archive member is now parsed, also one no one needs. An object whose string
table does not end its last name is refused, so such a member is skipped unless
the program needs it.

Counts match the old runner: 5,905 objects, 334,595 globals and 333,778 archive
names. Phase timings after the change were about 19 ms for inputs, 35 ms for
archive members, 4 ms for `dlsym` and 62 ms to finish.

## A/B on one build

All timings in this section and the next are from the runner at `4740abb`, the
code this change merges, against main's runner at `ab337bd`. Both ran the same
rust-analyzer build. Thirty rounds alternated the order of the runners.
Each measured `--version` and a fresh headless Vim, server and checked LSP
document symbol, using the T46 probe (`bench_lsp.probe`). See the
[rows](runner-launch.csv) and [script](../../../scripts/bench_runner_ab.py).

| Seconds | Old runner p50 / p95 | New runner p50 / p95 |
| --- | ---: | ---: |
| `rust-analyzer --version` | 0.304 / 0.320 | 0.154 / 0.159 |
| Launch to checked LSP answer | 0.320 / 0.337 | 0.172 / 0.179 |
| Server start through `initialize` | 0.298 / 0.313 | 0.150 / 0.156 |

The same program on runners built with a fixed thread limit, `--version`, 20
rounds with a rotating order ([rows](runner-threads.csv)). One thread shows what
sizing the tables once and hashing ahead give without any parallel work:

| Seconds | Old runner | 1 thread | 2 | 4 | 8 |
| --- | ---: | ---: | ---: | ---: | ---: |
| p50 | 0.311 | 0.240 | 0.183 | 0.158 | 0.155 |
| p95 | 0.327 | 0.257 | 0.189 | 0.166 | 0.162 |

200 launches in a row with the new runner all printed the right version, exited
with 0 and wrote nothing to stderr.

CPU and memory were measured on an earlier revision of this change, before it
refused unterminated string tables. CPU use was about unchanged.
`/usr/bin/time -l` reported 10 rust-analyzer `--version` runs per runner during
other builds. The old runner averaged 0.24 s user and 0.11 s sys. The new one averaged 0.16 s user and 0.18 s sys.
Peak RSS was 757 and 744 MiB, mostly mapped inputs. A 12-object `println!`
program stayed below `time`'s 10 ms resolution in both, but peak RSS increased
from 4 to 9 MiB because of worker stacks and their allocator.

## Edit to the first checked LSP answer

`scripts/bench_lsp.py --native-base` builds both its base and candidate through
`zrust cargo`. Each uses its own installation and native runner, and a separate
Cargo graph keyed by its tools. Here the only differing file was `zrust-jit`.
The base used main's runner and the candidate used this change. The third mode
remains stock nightly. Each round rotated the order. See the
[75 observations](runner-lsp.csv).

| Seconds | Nightly | Old runner | New runner |
| --- | ---: | ---: | ---: |
| Body p50 | 5.84 | 2.68 | **2.53** |
| Body p95 | 6.99 | 2.77 | **2.61** |
| Body save through Cargo, p50 | 2.87 | 2.28 | 2.30 |
| Body server start through `initialize`, p50 | 2.93 | 0.365 | 0.212 |
| No change | 3.75 | 0.84 | 0.55 |
| Public API | 6.87 | 3.62 | 3.48 |
| Toggle feature | 32.75 | 32.49 | 32.94 |
| Restore sources and features | 10.72 | 6.35 | 5.36 |
| Cold build, dependencies included | 39.41 | 39.73 | 39.92 |

Only the body rows are repeated (20 edits); the others are single observations.
The runner plays no part in a build, so this change does not shorten a cold
build: it saves about 0.15 s each time a built program starts.

Every native build compiled with zjit only. All five LLVM counters were zero,
the driver rejected no build script probe and the editor checked each unique
version.

## Not changed

Mapping and relocating faster does not touch what rustc does on the edit
path. Rustc's work is about 2.1 s of the 2.7 s. The `__unwind_info` build
(~23 ms), the instruction cache flush over the image (~9 ms) and countIndirections
(~11 ms) remain on the calling thread.

## Commands

The machine was an Apple M3 Max with 16 cores and 64 GiB on macOS 27.0.1
(26A434), with Vim 9.1. The toolchain was Zig 0.17.1 and nightly-2026-11-24.
rust-analyzer was at `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`. Both
installations were built from this branch. The old one's `zrust-jit` was built
from main's `src/jit` and `src/jit_main.zig`.

```sh
zig build                                   # the candidate in zig-out
# old/ and new/: bin/{zrust,zrust-rustc,zrust-codegen,zrust-jit,zrust-jit-ld}, lib/libzrust_shim.dylib;
# old/bin/zrust-jit from main, everything else the same files
python3 -B scripts/bench_lsp.py --checkout <rust-analyzer at ab4c80c> --base old --prefix new \
  --native-base --out <new directory> --rounds 20
# one build, both runners: ra-old and ra-new are `exec <runner> <manifest> "$@"`
python3 -B scripts/bench_runner_ab.py --dir <dir with ra-old, ra-new and editor/> \
  --version "rust-analyzer 0.0.0" --rounds 30
```
