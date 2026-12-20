---
title: "T49: serde, regex and ripgrep through zjit alone"
tags:
  - zrust
  - research
---

# T49: serde, regex and ripgrep through zjit alone

Phase A8 names these crates. Each was tested with stock rustc, then with strict `zrust cargo test`, which has no LLVM
fallback, and where that stopped, with `ZRUST_BACKEND=auto` to list everything zjit refuses.

With [pyrlyn/zjit#129](https://github.com/pyrlyn/zjit/pull/129) all three pass in strict mode: the last section. The
sections before it are the state that led there.

| Project | Commit | Stock | Strict | With the LLVM fallback |
| --- | --- | ---: | --- | --- |
| serde 1.0.230 | `0233d41` | 479 passed | **479 passed**, 87 compilations, every LLVM counter zero | not needed |
| regex 1.13.2 | `4226f21` | 1,413 passed | `aho-corasick` does not compile | 1,413 passed |
| ripgrep 16.0.0 | `669cb4c` | 1,377 passed | `aho-corasick` does not compile | 1,377 passed |

## One function family holds both

| Build of every test, unoptimized | Units | zjit | LLVM |
| --- | ---: | ---: | ---: |
| regex | 281 | 280 | 1 |
| ripgrep | 387 | 386 | 1 |

The one unit is the same: `aho-corasick` 1.1.5, its NEON Teddy searcher. `Vector::for_each_64bit_lane` takes a
`uint8x16_t` and returns an `Option<Match>` in memory. zjit refuses 5 such signatures and 16 calls of them:

> combining a vector ABI signature with an indirect or pair result or other calling convention is not supported by zjit

A program of its own:

```rust
use std::arch::aarch64::*;

#[inline(never)]
fn scaled(v: uint8x16_t, scale: u64) -> Option<(u64, u64)> {
    let lanes = unsafe { std::mem::transmute::<uint8x16_t, [u64; 2]>(v) };
    (lanes[0] != 0).then(|| (lanes[0] * scale, lanes[1] * scale))
}

fn main() {
    let v = unsafe { std::mem::transmute::<[u64; 2], uint8x16_t>([3, 5]) };
    println!("{:?}", scaled(v, 7));
}
```

It cannot be lifted in ZRust. The check in `src/codegen/zjit/body.zig` mirrors zjit's own: the verifier of the pinned
`pyrlyn/zjit` (`5ba4be4`, `src/core/ir.zig`) returns `TypeMismatch` for a vector parameter or argument beside `sret`
or a second result, and its tests hold it to that. On AArch64 the two do not compete for registers: the vector goes in
`v0` to `v7`, the address of the result in `x8`, a pair comes back in `x0` and `x1`.

zjit's code generator already does that; only the verifier stands in the way. A local copy of zjit with the refusal
lifted for parameters and arguments (a vector result beside another result stays refused), and ZRust built on it with
its own checks lifted, gave on the same machine:

| Project | Strict, experimental zjit | LLVM services |
| --- | --- | ---: |
| regex 1.13.2 | 1,413 passed, as stock | 0 in 60 compilations |
| ripgrep 16.0.0 | 1,377 passed, as stock, with T51 | 0 in 87 compilations |

Four functions that take vectors (of 16 and of 8 bytes, and past `v7` on the stack) and return a struct in memory or a
pair gave the same results with stock rustc on either side of the call and with zjit on both. This is an experiment,
not a change here: it needs a release of zjit with its own tests, and the new pin.

## The same cause leads the generated programs

`scripts/difftest.py` at `70c6d31`, `--jobs 8`. No program gave a wrong result in any configuration:

| Seed | Programs | Strict match | Strict refused | Refused in T26 |
| --- | ---: | ---: | ---: | ---: |
| 2 | 300 | 219 | 81 | 244 |
| 3 | 400 | 303 | 97 | 310 |
| 4 | 300 | 224 | 76 | |

Programs by what zjit refused in them, of the 254 refused. A program can have more than one reason:

| Reason | Programs | The only reason |
| --- | ---: | ---: |
| A vector beside an indirect or pair result | 135 | 133 |
| A 128-bit integer on the stack | 66 | 62 |
| A pair of a 128-bit integer and a float | 26 | 24 |
| A wide scalar pair on the stack | 17 | 14 |
| Packed named stack arguments beside an unproven cast | 8 | 7 |
| A value in registers of mixed kinds | 8 | 8 |

## After pyrlyn/zjit#129

zjit's verifier takes a vector argument beside a result in memory or in a pair, and ZRust no longer refuses it. The
same commits, commands and machine, ZRust at main `09e7a13` with this change:

| Project | Stock | Strict | Compilations | LLVM services |
| --- | ---: | ---: | ---: | ---: |
| regex 1.13.2 | 1,413 passed | **1,413 passed** | 60 | 0 |
| ripgrep 16.0.0 | 1,377 passed | **1,377 passed** | 87 | 0 |

Generated programs that strict mode refuses, with no wrong result in any configuration:

| Seed | Programs | At `70c6d31` | With T50 | With T50 and this change |
| --- | ---: | ---: | ---: | ---: |
| 2 | 300 | 81 | 49 | 11 |
| 3 | 400 | 97 | 63 | 9 |
| 4 | 300 | 76 | 46 | 6 |

Each of the 26 that are left has one reason:

| Reason | Programs |
| --- | ---: |
| A vector zjit has only a shape for, in a function that returns a pair with a float | 9 |
| Packed named stack arguments beside an unproven cast | 9 |
| A value in registers of mixed kinds | 8 |

`tests/support/vector_abi_callee.rs` and `vector_abi_caller.rs` check the vectors against stock rustc on either side of
the call, `darwin_vector_abi.rs` against Clang.

## How it was run

Apple M3 Max, macOS 27.0.1, `nightly-2026-11-24`, ZRust at `70c6d31` (main `ad44d10` with T47.3). serde's strict run
needs the rule of that change that a command line with `-Zthreads` keeps it: its `trybuild` test passes one. The
fallback runs used the same installation with `RUSTC=zrust-rustc`. regex asks for `opt-level = 3` in its test profile;
for the table of units it was built with every `opt-level` at 0, so that each unit reached zjit.

```sh
export RUSTUP_TOOLCHAIN=nightly-2026-11-24 CARGO_INCREMENTAL=0 ZRUST_ZJIT_VERBOSE=2 ZRUST_BACKEND_AUDIT=1
zrust cargo test --offline --workspace --no-fail-fast                          # strict
RUSTC=zrust-rustc ZRUST_BACKEND=auto CARGO_PROFILE_DEV_OPT_LEVEL=0 \
  cargo test --offline --workspace --no-fail-fast 2> build.log                 # with the fallback
scripts/zjit_coverage.py < build.log
python3 scripts/difftest.py --seed 2 --count 300 --jobs 8
```
