---
title: "Difftest: aggregate values through control-flow joins"
tags:
  - zrust
  - research
---

# Difftest: aggregate values through control-flow joins

Part of #54. [`DIFFTEST.md`](../DIFFTEST.md) generated tuples, arrays and structs only as literals, constructors and
call results, and joined control flow only for scalars. This run covers the missing combination, aggregate values out
of a join: `if` and `match` arms that build the value, a `for` loop that carries it and replaces it under a condition,
and a `loop` that carries it and `break`s with it. The per-program results are in
[`data/difftest-joins/programs.tsv`](data/difftest-joins/programs.tsv).

## Setup

| | |
| --- | --- |
| Host | Apple M3 Max, macOS 27.0 arm64, shared with other jobs (load average 19 to 28 during the run) |
| rustc | `rustc 1.102.0-nightly (20fe935d5 2026-11-23)`, LLVM 23.1.6: the pinned `nightly-2026-11-24` |
| zjit | `pyrlyn/zjit` at `bb4c7bb90755d8167e7281e4f34a9f789683aaf2` (the pin of `build.zig.zon`) |
| zrust | `d1582bf`: `main` at `69947b8` plus the generator change, clean tree (`zrust_dirty: false` in the report) |
| Flags | `--edition 2021 -C overflow-checks=on -C debug-assertions=on --cap-lints allow`, `ZRUST_VERIFY_IR=each` |

```sh
mise run build
for s in 1 2 3; do mise run difftest -- --seed $s --count 80 --jobs 8 --json joins-s$s.json; done
```

## Results

Programs 0 to 79 of seeds 1, 2 and 3: 240 programs, all valid. Stock rustc compiled every one, and its `-O0` and `-O2`
builds agreed on all of them. 85 programs had aggregate joins, 3,301 in all.

| Programs | Count | `zjit-O0` | `zjit-O0-g` | `zjit-O0-mir2` | `auto-O0` (units zjit / LLVM) | `llvm-O0` | `llvm-O2` |
| --- | ---: | --- | --- | --- | --- | --- | --- |
| With aggregate joins | 85 | 85 match | 85 match | 85 match | 85 match (258 / 0) | 85 match | 85 match |
| Without | 155 | 155 match | 155 match | 155 match | 155 match (471 / 0) | 155 match | 155 match |

No program was `mismatch`, `refused`, `error` or `timeout`. In `auto-O0` no unit fell back to LLVM, so no fallback
hid a zjit failure. The three seeds took 39.4, 36.0 and 35.6 s with 8 jobs, on a busy host.

## What this does and does not show

- The outcomes stay distinct: a known refusal (`refused`), a fallback in `auto-O0` (counted units and reasons; a
  fallback without a refusal is an `error`) and a wrong result (`mismatch`). None occurred here.
- A negative result: zjit and LLVM handled these joins on 85 programs without a difference from stock rustc. It is
  not proof that every aggregate join is lowered correctly.
- MIR has no phi nodes. An aggregate join is one local assigned on several paths. Whether a code generator turns it
  into an SSA join or keeps it in memory depends on its layout, and this run does not inspect zjit's IR.
- With the joins switched off, seed 1 gives the programs it gave before (a test pins the old digest), so seeds in
  earlier reports still name the same programs. With them on, programs 2, 4 and 6 of seed 1 changed.
