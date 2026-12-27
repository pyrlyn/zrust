---
title: "T71. A crate hash that survives moved lines"
tags: [zrust, research]
---

# A crate hash that survives moved lines

In #117 the crate hash of a strict debug library is a hash of its metadata bytes. rustc writes every span as a
position counted from the start of its file, so a body edit that adds a line changes the hash of every item below it,
and every crate above is compiled again. T71 hashes what the metadata says without where
(`shim/src/interface_digest.rs`). It keeps absolute positions only for what dependents copy into their own code:
MIR in the metadata (generic, `#[inline]`, `const` items, `const fn`) and macro definitions. Spans in files of other
crates and their expansions are listed beside the metadata (`<stem>.zrleaks`), and a dependent compares those crates'
metadata by all their bytes. The idea of interface digests with spans relative to their item comes from Anthropic's
Rattle (<https://github.com/anthropics/rattle>, checked 2026-12-21). Only the idea is taken.

## Generated workspaces

`scripts/bench_reuse.py`, 10 rounds, arms alternating in each round. A is #117 (`13ef258`), B is this branch
(`337c183`). Both use nightly-2026-11-24 and strict debug on ZJIT. The `line` scenario is the same body edit as `body`,
plus one comment line in the bottom library's only private function, above every public item. Seconds to a built and
relaunched program; the difference is the median of the 10 in-round differences B − A.

| Shape | Scenario | rustc A | rustc B | A p50 | A p95 | B p50 | B p95 | B − A | B faster |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| wide:50 | line | 40 | 1 | 1.378 | 1.470 | 0.600 | 0.752 | −0.793 | 10/10 |
| wide:50 | body | 1 | 1 | 0.567 | 0.651 | 0.623 | 0.807 | +0.059 | 4/10 |
| wide:50 | API | 40 | 40 | 1.409 | 1.467 | 1.374 | 1.459 | −0.037 | 9/10 |
| wide:50 | cold | 51 | 51 | 2.238 | 2.350 | 2.159 | 2.446 | −0.047 | 6/10 |
| wide:50 | prepared body | 2 | 2 | 0.752 | 0.929 | 0.769 | 0.789 | +0.001 | 5/10 |
| deep:20 | line | 21 | 1 | 1.753 | 1.859 | 0.663 | 0.824 | −1.077 | 10/10 |
| deep:20 | body | 1 | 1 | 0.625 | 0.793 | 0.661 | 0.842 | +0.042 | 4/10 |
| deep:20 | API | 21 | 21 | 1.778 | 1.826 | 1.747 | 1.909 | −0.009 | 5/10 |
| deep:20 | cold | 21 | 21 | 2.371 | 2.646 | 2.397 | 3.015 | +0.041 | 2/10 |
| deep:20 | prepared body | 2 | 2 | 0.695 | 0.740 | 0.741 | 0.870 | +0.040 | 1/10 |

Data: [wide rows](relative-wide-50.csv), [wide summary](relative-wide-50-summary.csv),
[deep rows](relative-deep-20.csv), [deep summary](relative-deep-20-summary.csv).

- A line added to a body now costs what a body edit costs: one rustc instead of every crate above.
- The body rows of B are 40–60 ms slower in 6 of 10 rounds, and the prepared body rows of deep in 9 of 10. The digest
  itself is not that cost: one direct `zrust-rustc` compile of the generated bottom library, 22 alternating runs,
  takes 0.150 s (p95 0.162) with A and 0.145 s (p95 0.163) with B, and B wrote its `.zrleaks`. The rows do the same
  work in both arms, so treat this as the shared machine until a quieter run says otherwise.

## Correctness

`tests/support/reuse.py` (`mise run test-reuse`):

- A blank line, and a line added in a private body above public items, keep the hash; the dependent is restored.
- The restored dependent's `.rmeta`, `.rlib`, `.zrgenerics` and `.zrleaks` equal those of a fresh compile against the
  new dependency in another target directory, apart from the random part rustc puts in each invocation's object
  names.
- A line above a generic function changes the hash.
- A glob re-export lists the dependency in `.zrleaks`; a later body edit below it makes the dependent compare bytes and
  compile (`PositionsChanged`).
- In Zig: a stored message that points outside the unit's own sources and the toolchain's is not recorded.
- In the shim: every table and crate root field of the pinned rustc's encoder has a hashing call, and the copied
  encoder conditions match the pinned source.

## Limits

- The machine was shared: load average 21–45 during wide and 14–25 during deep.
- rust-analyzer was not measured. It needs about 25 GiB free, and 4.5 GiB were free. From a count over `hir-ty` and
  `hir-def` at rust-analyzer `ab4c80c6`, at most 23% and 18% of body lines sit where an added line moves nothing that
  dependents copy, so the gain there is bounded by that share.
- Proc-macro crates keep the byte hash of #117.
