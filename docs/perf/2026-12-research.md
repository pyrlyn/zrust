---
title: "Compile speed and memory after #29 and #30: where the time goes"
tags:
  - zrust
  - research
---

# Compile speed and memory after #29 and #30: where the time goes

Research for T22. It measures `main` at `db70a38` (after #29, the per-item scratch arena and fewer line rows, and #30,
lazy type names), profiles both halves of a build, and ranks what to do next. No code changes come with this report.

## Summary

- Of the 103 CPU seconds of tokio's clean test build, the code generator takes about 17 s and the shim's encoding
  about 6 s. The rest is rustc's front end, monomorphization and the linking of 144 test programs, which zrust does
  not touch. So everything below addresses about 22% of the build.
- In the code generator, **39% of the time is parsing text that zrust itself has just written**: `body.zig` prints
  zjit IR as text and `zjit.ir.parse` reads it back. zjit has a public builder (`ir.Func.emit`), so the text can go
  without a change to zjit. This is the largest single win: about 3 to 3.5 CPU seconds of the build.
- In the shim the time is spread out: turning rustc's MIR into `rustc_public` bodies (22%), ABIs of the functions a
  unit names (18%), types (17%), debug names of functions (14%), hashing with SipHash (7 to 9%) and allocation (15%).
- The stream is very redundant: `zstd -1` shrinks it 19 times. 27 to 30% of its bytes are the names of enum variants
  written as strings, and 29 to 37% are mangled symbol names, about half of them written twice.
- Peak memory is rustc's, not the code generator's: 507 to 517 MB for `rt_common`, of which 165 MB is the front end
  alone, about 230 MB arrives with monomorphization, and about 110 MB while the shim encodes.

## Method

Machine: Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1, with other work running (load average 7 to 26), so CPU times are
the figures to compare and wall times are noisy. rustc 1.100.0, Zig 0.17.1, LLVM 22.1.8, zjit at the pinned
`d11f60af`. Every figure is the median of 3 runs, and variants are run alternately (A, B, A, B, ...).

| Measurement | How |
| --- | --- |
| tokio clean test build | `cargo test -p tokio --features full --lib --tests --no-run` on tokio `0dfdc6ac`, `CARGO_INCREMENTAL=0`, a fresh target directory, under `/usr/bin/time -l` (as `scripts/bench_tokio.py` does) |
| per-crate rustc cost | a `RUSTC_WRAPPER` that runs each rustc under `/usr/bin/time -l` and keeps its arguments, environment and directory, so that one crate can be replayed alone |
| the streams | a wrapper in place of `zrust-codegen` that copies its standard input and arguments to a folder, then runs the real one: 274 runs, 550.1 MB |
| the code generator alone | each captured stream fed to `zrust-codegen` again with its arguments, one run after another |
| `rt_common` | the largest crate of the build (17 units, 89.2 MB of stream): its rustc replayed with `ZRUST_CODEGEN_THREADS=1`, and its stream replayed with `--threads 1` |
| CPU profiles | macOS `sample` at 1 ms on the replayed rustc and on the replayed code generator, symbols demangled with `llvm-cxxfilt` |
| memory | `/usr/bin/time -l` for the peak, and `ps` polled every 20 ms for rustc and the code generator apart |
| stream composition | a script that counts length-prefixed variant names, mangled symbols and type placeholders in the captured bytes; table shares from the JSON form of the same units (`ZRUST_KEEP_ZRMIR=1`) |

Not done: a heap profile by call site. `dhat` and `heaptrack` would be new dependencies, and the memory figures below
are resident-set sizes, which say how much and when but not who.

## Baseline

| Measurement | Runs | Median |
| --- | --- | --- |
| tokio clean test build: wall / CPU / peak RSS | 12.92 / 102.48 / 645.7; 12.68 / 102.6 / 661.3; 12.16 / 105.95 / 628.1 | 12.68 s / 102.6 s / 645.7 MB |
| `rt_common` rustc, 1 codegen thread: CPU / peak RSS | 4.19 / 517.2; 4.26 / 520.6; 4.53 / 517.7 | 4.26 s / 517.7 MB |
| `rt_common` stream | | 89.2 MB in 17 units (0.0 to 13.7 MB each) |
| code generator alone, `rt_common`, 1 thread: CPU / peak RSS | 1.65, 1.69, 1.66 | 1.66 s / 195.0 MB |
| code generator alone, all 274 runs: CPU | 17.29, 16.72, 16.46 | 16.72 s, largest run 262 MB |

These match the figures the task started from (12.6 s / 114.4 s / 630 MB; 4.18 s / 517 MB; 89.2 MB; 1.65 s / 195 MB)
except the build's CPU time, which is 10% lower here; the machine's load differs between the two sessions.

The 283 rustc processes of the build add up to 106.2 CPU seconds. The heaviest: `rt_common` 5.0 s, tokio's library
4.9 s and 3.3 s (two builds of it), `futures_concurrency` 3.0 s, `proptest` 2.1 s, `syn` 2.1 s.

## Where the build's time goes

| Part | CPU seconds | Share | How it was found |
| --- | --- | --- | --- |
| Code generator (274 runs) | 16.7 | 16% | replay of every stream |
| Shim encoding | about 5.7 | 6% | 919 ms for `rt_common`'s 89.2 MB, scaled to 550.1 MB |
| Everything else: front end, monomorphization, metadata, linking | about 80 | 78% | the remainder |

For `rt_common` alone (4.26 CPU seconds): the front end up to metadata is 0.44 s; collecting and partitioning the
mono items 0.44 s; the shim's encoding 1.0 s; the code generator 1.66 s; the rest is linking and rustc's shutdown.

## Hot spots: the shim

1014 ms of samples inside `rustc_internal::run` for `rt_common` (1 ms per sample; shares are of that time).

| # | Where | ms | Share | What it is |
| --- | --- | --- | --- | --- |
| 1 | `Encoder::terminator` | 263 | 25.9% | calls: callee symbols, ABIs, constants, caller locations |
| 2 | `Instance::body` (`rustc_public`) | 224 | 22.1% | rustc clones the MIR, substitutes the generic arguments (`fold_with`) and converts it to stable MIR (`BodyBuilder::build`, 136 ms) |
| 3 | `Encoder::fn_symbol` | 223 | 22.0% | for every function a unit names: `abi_of_instance` 164 ms (`encode_fn_abi` 136, `arg_abi` 97), symbol mangling 40 ms |
| 4 | `Encoder::ty` | 173 | 17.1% | types and layouts, once per unit and type |
| 5 | `Encoder::subprogram` | 143 | 14.1% | debug information of functions: `push_generic_args` 53 ms and `def_path_str_with_args` 41 ms print names |
| 6 | allocator: `malloc`, `free`, `realloc`, `memmove` | about 150 | 15% | spread over all of the above: the `Module` tree, `Vec` growth (`RawVec` grow 52 ms, `memmove` 42 ms) |
| 7 | building `Vec<Scope>` | 88 | 8.7% | scopes of a body, with the subprogram of every inlined callee |
| 8 | SipHash | 60 to 90 | 6 to 9% | `Sip13Rounds::write` 45 ms, `DefaultHasher::write` 15 ms, hashing whole `FnAbi` values 29 ms |
| 9 | building `Vec<Variant>` | 75 | 7.4% | fields and variants of ADTs |
| 10 | `Encoder::constant` | 67 | 6.6% | constants and their allocations |
| 11 | `binary::to_vec` | 39 | 3.8% | serializing the tree; the output `Vec` starts empty and grows by doubling |
| 12 | `Encoder::caller_location` | 34 | 3.4% | |
| 13 | dropping the `Module` tree | 33 | 3.3% | |

Rows overlap: 1, 3, 4 and 5 call each other. Outside this: the main thread waits 737 ms for the code generator after
the last unit is sent (1 thread), and `collect_and_partition_mono_items` is 435 ms.

## Hot spots: the code generator

1312 ms of busy samples for `rt_common`'s stream with one thread (shares are of that time).

| # | Where | ms | Share | What it is |
| --- | --- | --- | --- | --- |
| 1 | `zjit.ir.parse` | 511 | 38.9% | parsing the text IR that `body.zig` wrote: `findScalarPos` 123, own code 113, `eqlBytes` 92, `TokenIterator.peek` 78, `trim` 67, `parseInt` 21 |
| 2 | `object.Module.addFunc` | 249 | 19.0% | the real work: instruction selection (`aarch64.compiler.lower` 189), register allocation (`allocateLive` 41, `linearScan` 40) |
| 3 | `compileLlvm` | 219 | 16.7% | the units zjit refuses |
| 4 | `Body.lowerBody` | 152 | 11.6% | ZRMIR to text IR, of which formatting numbers and names is a part |
| 5 | `zrmir.load` | 74 | 5.6% | decoding (`Reader.value` 54) and validating (19) |
| 6 | `regalloc.verifySource` | 74 | 5.6% | a check zjit runs in safe builds |
| 7 | `writeMachO` | 33 | 2.5% | object emission, line tables included |

Rows 1 and 4 together are half of the code generator's time on a zjit unit, and neither produces anything: the text
is an intermediate form between two halves of the same process.

### With pyrlyn/zjit#96

zjit#96 (a faster text parser, fewer line-row lookups) was built into zrust with `zig build --fork=<zjit checkout>`
and replayed against `main`, alternating:

| | `main` | with zjit#96 | Change |
| --- | --- | --- | --- |
| `rt_common`, 1 thread, CPU | 1.84, 1.83, 1.83 | 1.59, 1.56, 1.59 | -13% |
| all 274 runs, CPU | 16.95, 17.02, 16.96 | 15.67, 15.75, 15.67 | -7.6% (1.3 s) |
| peak RSS, `rt_common` | 195.0 MB | 195.8 MB | none |

It removes about half of the parser's cost. Building the IR without text removes all of it and part of row 4.

## What the stream is made of

| | `rt_common` (89.2 MB) | all 274 streams (550.1 MB) |
| --- | --- | --- |
| names of enum variants, written as strings | 24.0 MB, 26.9% (3.26 million tags) | 165.7 MB, 30.1% (22.6 million) |
| mangled symbol names | 32.6 MB, 36.6% (119,856 names, 272 bytes each) | 157.2 MB, 28.6% |
| type-name placeholders of #30 (`<<zrust-type N>>`) | 2.7 MB, 3.0% | 24.6 MB, 4.5% |
| after `zstd -1` | 4.7 MB (19 times smaller) | |

The most frequent tags: `assign`, `direct`, `constant`, `copy`, `move`, `none`, `no_undef`, `adt`, `zero_sized`.

By table, from the JSON form of `rt_common`'s 17 units: functions 47.5% (blocks 41.2%), types 19.7%, subprograms
11.7%, function ABIs 10.1%, symbols 7.9%, layouts 1.3%, everything else under 1% each.

Repetition:

- Every symbol name is in the stream about twice: 781,596 names in all streams, 394,374 distinct. A subprogram carries
  its linkage name as text although, in `rt_common`, 39,285 of 51,655 are also a symbol of the same unit.
- Types repeat across the units of a crate: 132,717 type entries in `rt_common`'s 17 units, 28,041 distinct (4.7
  times). Symbols repeat 1.7 times. Subprograms and function bodies do not repeat (1.03 and 1.01 times).
- Across crates almost nothing repeats by name: 390,118 of 394,374 symbols are named by one crate only.

## What #30 left

- **Names still printed eagerly:** the debug names of functions. `Encoder::subprogram` prints the item name and its
  generic arguments for every function and every inlined callee (94 ms of 1014, 9%). They cannot be deferred the way
  type names were: a unit that goes to LLVM writes them into DWARF. zjit, which compiles 937 of the 1034 units of the
  build, reads no subprogram name at all, but the shim does not know which units those will be.
- **What the placeholder costs:** 3.0 to 4.5% of the stream (about 20 bytes for each type). Type names proper are
  gone from the stream.
- **Numeric ids with a side table:** types are already referred to by number everywhere; only the `name` field of a
  type is text. Writing the type's id there (or nothing, the id being the index) would save those 3 to 4.5%, at the
  price of a format change. It belongs with the compact form below, not on its own.

## Memory

| When (`rt_common`, default threads) | rustc | code generator |
| --- | --- | --- |
| front end only (`--emit=metadata`) | 165 MB | |
| when the code generator starts (monomorphization done) | 394 to 400 MB | 23 MB |
| peak | 507 to 511 MB | 160 MB (104 MB with one thread) |
| while linking | 365 to 372 MB | |

- The build's peak RSS is rustc's. The shim adds about 110 MB to it while encoding: rustc's query caches filled on
  the shim's behalf (ABIs, layouts, instantiated MIR), `rustc_public`'s tables, and the `Module` tree of the unit in
  hand. Which of these dominates is not known without a heap profile.
- The code generator's 195 MB in the replay overstates a real build: a replay delivers the whole stream at once, so
  all 17 units wait in memory for the one worker. In the build the shim is the slower side and the peak is 104 MB
  (one thread) to 160 MB (default). A unit's bytes are freed when its object is written.

## Structural findings

- **Text between `body.zig` and zjit.** See above; the largest win.
- **The binary form writes tags as strings.** A third of the bytes. The cost in CPU is small (decoding is 5.6% of the
  code generator and serializing 3.8% of the shim), so numbers for tags save bytes and memory more than time.
- **Streaming parse.** A unit is read whole (`readAllocAll`) and decoded into an arena, strings pointing into the
  bytes. Decoding as bytes arrive would not save much: the largest unit is 13.7 MB and the code generator is not the
  process that peaks.
- **Work repeated across units.** Types, layouts and ABIs are encoded again in every unit that names them (types 4.7
  times in `rt_common`). A table for the whole crate would save part of `Encoder::ty` on crates with many units, but
  units are compiled, cached and reused one by one, and each must stay complete on its own.
- **Pipelining.** It is already there: units are streamed as they are encoded and compiled as they arrive. With the
  default thread count the code generator keeps up with the shim. The shim itself encodes on one thread
  (`rustc_public`'s context is one thread's); that 1 s for `rt_common` is the serial part.
- **Object cache.** The key is stable: the stream of `rt_common` is byte-identical between two builds. Replaying all
  274 runs with `ZRUST_OBJECT_CACHE`: cold 20.58 CPU s (3.6 s more than without the cache) and 31 s of wall time
  (twice as long); warm 3.84 CPU s (-77%) but 11.9 to 14.9 s of wall time, no better than without the cache
  (15.3 s). So the cache saves CPU and not time in this measurement, and something in it waits. That needs a look
  before the cache is worth turning on by default.
- **zjit coverage.** 97 of 1034 units go to LLVM, and they cost 16.7% of `rt_common`'s code generation. The reasons,
  by count: LLVM intrinsics (29), aggregates passed directly (28), other intrinsics (7), statics the linker must keep
  (5), C-variadic functions (10), narrow integers on the stack (4), 128-bit integers (5). This is `roadmap.md`'s
  "more zjit coverage" and needs zjit work.

## Candidates

Gains are estimates for tokio's clean test build (103 CPU seconds, 646 MB peak) unless they say otherwise.

| # | Candidate | Estimated gain | Risk | Effort |
| --- | --- | --- | --- | --- |
| 1 | Build zjit IR with `ir.Func`'s builder instead of text and `ir.parse` | 3 to 3.5 CPU s (about 0.5 of `rt_common`'s 1.7 s in the code generator); a few MB | medium: `body.zig` is 3,400 lines with 142 emitting sites; the replay of 274 streams checks that every object stays byte-identical | large |
| 2 | Shim: `FxHashMap` (rustc's own, no new dependency) for the encoder's tables, and one output buffer reused across units | 0.4 to 0.6 CPU s; a few MB | low: the stream must stay byte-identical, which the capture checks | small |
| 3 | Object cache: find what the wall time waits for | none for a clean build; makes the opt-in cache pay off in time, not only in CPU | low | small to medium |
| 4 | Compact binary form (version 10): variant tags as numbers, a subprogram's linkage name as a reference to its symbol, no type-name placeholder | about 0.5 CPU s; the stream 35 to 45% smaller (about 200 MB of 550), unit buffers in the code generator with it | medium: the order of variants becomes part of the format, so both sides need a check that they agree | medium |
| 5 | Adopt zjit#96 (release, pin bump) | 1.3 CPU s measured; mostly superseded by 1, which leaves only its line-row part | low; a pin bump needs the owner's word | small |
| 6 | Read rustc's MIR directly instead of through `rustc_public` bodies | about 1.2 CPU s (22% of encoding), and less memory in rustc | high: the encoder is written against `rustc_public`'s types | large |
| 7 | A table of types, layouts and ABIs for the whole crate | part of `Encoder::ty` on crates with many units; unknown for the build, where most crates have few | high: units stop being complete on their own, which the object cache and incremental reuse rely on | large |
| 8 | More zjit coverage (intrinsics, aggregates passed directly, C variadics, 128-bit integers) | up to the 16.7% LLVM takes of a crate like `rt_common` | medium, in zjit | large |
| 9 | Debug names of functions only for the units that need them | up to 9% of encoding (0.5 CPU s) | high: needs the code generator to ask back, or the shim to know the backend of a unit in advance | large |

Order of work: 1, 2, then 3 and 4. Candidates 5 to 9 are left for later tasks: 5 waits for a zjit release, 8 is zjit
work, 6, 7 and 9 change how the two halves are built.

## Reproducing

1. Build: `mise run build`.
2. The build's figures: `scripts/bench_tokio.py` (see `docs/BENCH_TOKIO.md`).
3. Capture: put a script named `zrust-codegen` in a copy of `zig-out/bin` that copies its standard input, arguments
   and working directory to a folder and then runs the real binary; build tokio once with that copy.
4. Replay one capture: `zrust-codegen <saved arguments> < <saved input>` in the saved directory, under
   `/usr/bin/time -l`; add `--threads 1` for a profile that is not split across threads.
5. Profile: `sample <pid> 5 1 -file out.txt` while the replay runs (`docs/BENCH_TOKIO.md`, "Profiling the code
   generator").
