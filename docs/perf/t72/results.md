---
title: "T72: starting a JIT program from its stored image"
tags:
  - zrust
  - research
---

# T72: starting a JIT program from its stored image

`zrust-jit` linked the whole program in memory at every start. Now it can keep the linked image, start from it, and
after an edit link only the inputs that changed ([ZJIT](../../ZJIT.md#the-stored-image)). This measures starts only:
no build gets faster, and the store costs disk.

## Method

`scripts/bench_jit_image.py`, 2026-12-22, Apple M3 Max, macOS 27.0.1, load average 3 to 5 before and after. "Before"
is the runner of `69947b8`, built the same way (`safe`, the default mode). Every row is one process, from spawn to
exit. The kinds alternate, each round in the opposite order of the one before. 20 rounds for rust-analyzer
(`--version`; 134 objects, 192 archives), 40 for a small program. The inputs are a debug build of rust-analyzer made
earlier; the edits change one letter of a constant string in a copy of one input, so they stand for the runner's part
of an edit and leave rustc and Cargo out. Raw rows: [rust-analyzer](rust-analyzer-starts.tsv),
[small program](small-program-starts.tsv).

## rust-analyzer

| Start | p50 ms | p95 ms |
| --- | ---: | ---: |
| before | 117.2 | 128.4 |
| after, the image turned off | 117.3 | 123.5 |
| after, from the image | 32.2 | 33.9 |
| after, the start that stores the image | 222.8 | 305.4 |

The first start after an edit, and the one after that:

| Edited input | before, p50 / p95 | patched, p50 / p95 | next start, p50 / p95 |
| --- | ---: | ---: | ---: |
| one object of the program | 117.1 / 124.4 | 42.4 / 50.6 | 32.5 / 34.1 |
| `parser` (1.4 MiB) | 117.2 / 121.6 | 37.8 / 40.0 | 32.7 / 34.1 |
| `ide_db` (19 MiB) | 115.8 / 119.4 | 57.7 / 60.9 | 34.8 / 35.9 |
| `rust_analyzer` library (68 MiB) | 115.9 / 122.8 | 96.0 / 111.0 | 36.9 / 38.0 |
| `hir_ty` (129 MiB) | 114.6 / 118.7 | 132.4 / 143.5 | 37.9 / 40.6 |

- The unit of an edit is an input, so an edit costs what its crate's archive costs. **For the largest crate the patched
  start is slower than a full link, by 18 ms**; the start after it makes up for that.
- Storing costs about 105 ms more than a link, once. It happens on the second start that has no use for an image.
- On disk: 111 MiB for the image and 22 MiB for the patch after editing `hir_ty`.
- Against the 2.5 s body-edit loop of T45 the gain is 20 to 80 ms, 1 to 3%.

## A small program

| Start | p50 ms | p95 ms |
| --- | ---: | ---: |
| before | 5.4 | 6.0 |
| from an image | 5.1 | 5.5 |
| the start that stores it | 6.1 | 6.5 |

Too little to be worth a file for every test program, so an image under 32 MiB is not stored.

## Not measured

The whole loop from an edit to rust-analyzer's first answer: the build it needs did not fit on the machine's disk.
That Cargo's builds keep the image, and that an edit through them patches it, is checked on a small package
(`tests/support/jit-image.py`, part `cargo`), not timed.
