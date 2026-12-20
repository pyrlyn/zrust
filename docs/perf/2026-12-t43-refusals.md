---
title: "What zjit refuses in strict debug builds of Tokio and rust-analyzer (T43)"
tags:
  - zrust
  - research
---

# What zjit refuses in strict debug builds of Tokio and rust-analyzer (T43)

T43 makes zjit compile everything that a debug build of Tokio's tests and of rust-analyzer needs, so that
`ZRUST_BACKEND=zjit` builds both with no LLVM fallback. This report is the starting point. It lists every refusal in
both builds, grouped by construct, with the units and crates each one keeps on LLVM. The constructs were fixed in the
order shown here, most blocking first.

## How it was measured

ZRust at 672da25 (#77), macOS arm64. Each build started from an empty target directory:

```
RUSTC=zig-out/bin/zrust-rustc CARGO_INCREMENTAL=0 ZRUST_ZJIT_VERBOSE=2 ZRUST_BACKEND_AUDIT=1 ZRUST_BACKEND=<auto|zjit> \
  cargo <args>
python3 scripts/zjit_coverage.py < <cargo log>
```

| Project | Commit | Cargo arguments |
| --- | --- | --- |
| Tokio | 0dfdc6a | `test -p tokio --features full --lib --tests --no-run` |
| rust-analyzer | ab4c80c | `build -p rust-analyzer --bin rust-analyzer` |

The outputs of `zjit_coverage.py` (text and `--json`), and the sums of the `zrust-backend-audit-v1` lines, are in
`docs/perf/data/t43/`, named `<project>-<backend>`; `rust-analyzer-auto-after-t43.4` is the run after T43.2–T43.4.

## Tokio: nothing refused

| Backend | Units | zjit | LLVM | Exit |
| --- | --- | --- | --- | --- |
| `auto` | 1031 | 1031 | 0 | 0 |
| `zjit` | 1031 | 1031 | 0 | 0 |

## rust-analyzer: 67 units refused

With `auto`, 908 units, 805 compiled by zjit, 103 by LLVM:

- 67 units hold a construct that zjit refuses. They are counted below.
- 36 units come from the 8 packages that rust-analyzer's `[profile.dev.package]` builds with `opt-level = 3`: rowan,
  rustc-hash, smol_str, text-size, serde, salsa, dissimilar and miniz_oxide. zjit writes only unoptimized code, so
  these go to LLVM whatever they hold. They are not a construct, and T43 does not count them; T42 decides how a strict
  build treats them.

Without them: 872 units, 805 on zjit (92.3%). `ZRUST_BACKEND=zjit` stops with exit 101 on 17 targets: dissimilar,
notify, oorandom, petgraph, ra-ap-rustc_pattern_analysis, rayon, rayon-core, rowan, rustc-hash (twice), the build
script of serde, smol_str, text-size, tracing-core, tracing-log, tracing-tree and zmij.

The strict run failed. Its verbose JSON covers only 474 observed native completions.
The audit counted 520 requested units, 490 native compilations and zero LLVM compilations.
The remaining 30 have no successful compilation recorded. The 100% share in the verbose subset
cannot establish build success or LSP functionality.

616 refusals in the 67 units. Columns:

- **units**: the units the reason appears in.
- **alone**: the units that this reason alone keeps on LLVM.
- **crates**: the crates the reason appears in.

| Reason | Units | Refusals | Alone | Crates | Fixed by |
| --- | --- | --- | --- | --- | --- |
| an integer of 128 bits | 23 | 132 | 13 | 9 | T43.4 (#82) |
| passing an integer narrower than 64 bits on the stack (unproven Apple ARM64 ABI shape) | 19 | 126 | 7 | 12 | T43.5 (#83) |
| the ZRMIR is inconsistent: a value that is not a scalar where one belongs | 16 | 65 | 9 | 9 | T43.3 (#78) |
| mixing packed named stack arguments with an unproven cast or pair layout | 14 | 59 | 6 | 8 | T43.5 (#83) |
| the static `_` in the section `_` (`__DATA,__mod_init_func`, the `ctor` crate) | 14 | 168 | 5 | 6 | T43.6 |
| the intrinsics `cttz`, `ctlz`, `ctlz_nonzero` of a 128-bit integer | 4 | 18 | 2 | 4 | T43.4 (#82) |
| the intrinsics `volatile_load`, `volatile_store` | 3 | 4 | 2 | 3 | T43.2 |
| the cast `float_to_int` to a 128-bit integer | 2 | 5 | 1 | 2 | T43.4 (#82) |
| the intrinsics `saturating_add`, `saturating_sub` of a 128-bit integer | 1 | 2 | 0 | 1 | T43.4 (#82) |
| an inline assembly optimization barrier | 1 | 9 | 0 | 1 | open |
| passing `_`, which is not a scalar, directly | 1 | 26 | 0 | 1 | open |
| the LLVM intrinsics `llvm.aarch64.neon.sqdmulh.v4i32`, `.v8i16` | 1 | 2 | 0 | 1 | open |

The last three are all in one unit of zmij, the float formatter.

The crates of each reason are in `rust-analyzer-auto.txt`. The ones that LLVM still compiles most are hir_ty (13
units), hir_def (7), hir_ide (5) and ide (4).

## After T43.2, T43.3 and T43.4

T43.2, T43.3 and T43.4 merged locally on top of #78, with the same build and `auto`:

- 908 units: 838 on zjit, 70 on LLVM. Of the 70, 36 are the opt-level units and 34 are refused.
- Without the opt-level units: 872 units, 838 on zjit (96.1%).

No refusal is left for 128-bit integers, volatile access or inconsistent ZRMIR. What remains (`rust-analyzer-auto-after-t43.4.txt`):

| Reason | Units | Refusals |
| --- | --- | --- |
| narrow integer on the Apple ARM64 stack | 19 | 126 |
| packed stack arguments mixed with a cast or pair layout | 14 | 59 |
| the static in `__mod_init_func` | 14 | 168 |
| zmij: an inline assembly optimization barrier | 1 | 9 |
| zmij: passing a non-scalar directly | 1 | 26 |
| zmij: NEON `sqdmulh` | 1 | 2 |

A successful strict build and a working LSP session remain unverified here.
