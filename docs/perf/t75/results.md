---
title: "T75: codegen inside zrust-codegen versus Forge"
tags:
  - zrust
  - research
---

# T75: codegen inside zrust-codegen versus Forge

T74's extra Cargo `--timings` build ([PR #172](https://github.com/pyrlyn/zrust/pull/172)) split each unit into
frontend and codegen sections. Summed codegen was about 40.9 s for ZRust and 14.4 s for Forge. The largest gaps
were `hir-ty` (6.51 vs 1.38), `hir-ide` (3.79 vs 0.23), `hir-def` (4.36 vs 1.39), `hir` (2.91 vs 0.31) and
`ide-assists` (2.40 vs 0.70). Those sections include rustc's collection after metadata, ZRMIR encoding, waiting
for `zrust-codegen`, and the code generator itself. They are not wall time of the build.

This note splits the work **inside** `zrust-codegen` on the same cold debug rust-analyzer sources build, names
the dominant internal step, and records what zjit's own checks cost there. The checks stay on
([Decision](#decision)). The 3-second sources goal in [cold-start.md](../cold-start.md) is unchanged. Nothing here
is a prepared-set or warm result.

## Dominant internal step

**Instruction selection (`isel`)**: zjit `addFunc` / `lower` through register allocation and machine-code
emission into the object. On one instrumented sources build before the trial, summed across every `zrust-codegen`
process (and across its threads, so the sum can exceed wall time):

| Step | Summed ms | Share of the five steps |
| --- | ---: | ---: |
| decode | 2,259 | 9% |
| lower (MIR → zjit IR) | 4,319 | 18% |
| **isel** | **9,607** | **40%** |
| write (object + DWARF + file) | 7,875 | 33% |
| LLVM | 0 | 0% |

LLVM is zero: every unit of this debug build is native. `hir-ty` is the heaviest crate (75,138 functions, 256
units, 4 threads): isel 1,814 ms, write 2,363 ms, lower 803 ms, decode 425 ms, process wall 2,556 ms. Cargo's
T74 codegen section for that crate was 6.51 s, so about four seconds of that section is still outside
`zrust-codegen` (collection, encode, wait).

Forge compiles in-process. ZRust's remaining isel cost on AArch64 was zjit's assembler, which
`aarch64_compiler.compile` always constructs as `AssemblerT(.{ .validate = true })`: operand checks and a
read-back of every encoded word, on every instruction. `regalloc.verifySource` also ran because zjit was built
`.safe`. Neither is part of the object.

## What was measured

The "after" figures below are of a trial build without zjit's checks:

1. **No operand validation in the AArch64 assembler.** `defineFunc` compiled through `aarch64_compiler.lower` with
   `AssemblerT(.{ .validate = false })`, then the same `addCode` / `addUnwind` / line rows as `Module.addFunc`.
   x86-64 and the text-IR shims still used `addFunc`.
2. **zjit built `.fast`, with `-Dvalidate=false -Dhooks=false`.** That drops `verifySource` and the other
   runtime-safety checks inside instruction selection and object writing. The MIR lowering in this repository
   stayed the default `.safe` build.

`ZRUST_CODEGEN_TIMES` (`1` or a file path) prints one `zrust-codegen-times-v1:` line per process so this split
can be taken again without a sampling profiler.

`--jobs` on `scripts/bench_cold.py` is the Cargo `-j` of those rows (default 16, as before). This host used 4.

## Before and after

Host: Apple M4 Pro (Virtual), 6 cores, 10 GiB, macOS 26.6.2. rust-analyzer
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`. rustc 1.102.0-nightly `20fe935d5`, Zig 0.17.1, LLVM 22.
`zrust cargo build --offline --locked -j4 -p rust-analyzer --bin rust-analyzer`, `ZRUST_BACKEND=zjit-debug`,
`ZRUST_INCREMENTAL=always`, empty `CARGO_TARGET_DIR`, dependencies already in `CARGO_HOME`. Base of the branch:
`a8a11bb`.

### The isel step (instrumented, one sources build each)

Times are summed milliseconds across threads. [before](times-before.csv), [after](times-after.csv).

| | Before isel | After isel | Before write | After write |
| --- | ---: | ---: | ---: | ---: |
| All processes | 9,607 | 8,377 | 7,875 | 4,227 |
| `hir-ty` | 1,814 | 1,517 | 2,363 | 458 |
| `hir-def` | 774 | 680 | 117 | 567 |
| `ide-assists` | 558 | 430 | 328 | 79 |
| `hir` | 334 | 178 | 2,265 | 54 |
| `hir-ide` | 116 | 125 | 37 | 34 |

Summed decode+lower+isel+write: 24,060 ms → 18,176 ms (24% less processor time in `zrust-codegen`). isel fell
13%; object write fell 46%, mostly DWARF emission once zjit is `.fast`.

`hir-ty`'s process wall on those two instrumented runs moved the other way (2,556 ms → 4,302 ms) while its
summed steps dropped. That wall is one process under the jobserver, not the build.

### Cold debug build from sources

Cargo's own "Finished … in" time, empty target, downloaded sources of the dependencies, nothing of the project
compiled. The before figure is the one instrumented sources build (the timers are opt-in clock reads; they are
not a second code path). After is five further sources builds with timing off. [rounds](rounds.csv).

| | Rounds | Cargo s (median [min..max]) | 3 s from sources |
| --- | ---: | ---: | --- |
| Before (timers on) | 1 | 37.13 | no |
| After (timers off) | 5 | **37.49** [35.56..41.07] | **no** |

The build wall did not move. Code generation of a library overlaps the frontends that follow; T47's frontend
alone on an M3 Max was already about 14 s for `cargo check`, and this 6-core VM spends ~37 s on the full debug
build. Making isel cheaper does not take the sources column to 3 s. A `total` through Vim cannot either: it
starts at Cargo and would be at least the build.

T74 on a similar virtual Mac, 10 rounds: ZRust `total` 31.614 s, Forge 35.934 s. ZRust was already faster on
`total` because of init. The codegen *section* was still slower. The trial cuts the internal isel and write
processor time of that section; it does not close the section gap, which still includes encode and wait, and it
does not make a sources build three seconds.

## Decision

The checks stay on. Without them an immediate that does not fit, a register given to two values or an overflow inside
zjit is silently wrong machine code in the program being built, and the tests of this repository would no longer see
it either. They cost processor time (24% of `zrust-codegen` here) and no build time that was measured.

`zig build -Dzjit-fast` builds zjit `.fast`, for repeating the second part of the trial. The first part needs a copy of
`Module.addFunc` in this repository and was not kept: an option of zjit itself is the place for it. Turning the checks
off pays only once code generation is on the critical path of the build.

## Correctness of the trial

`zig build test` (full suite). `zig test src/codegen/times.zig`. `hello`, `enums`, `line_tables`, `collections`
and `unwinding` compiled with `ZRUST_BACKEND=zjit-debug` and ran. Line tables and landing pads still come from
the same unwind/DWARF path as `Module.addFunc`.
