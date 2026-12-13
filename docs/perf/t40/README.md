# T40.1: remembered cache salts

A warm auto fallback hit cost about 27 ms against about 8 ms for a native hit: the LLVM salt of its entry needs the
LLVM version, and asking for it loaded the LLVM half (`dlopen` of `libzrust_codegen_llvm.dylib` and `libLLVM`: 16.5 to
17.9 ms alone, five runs). Every cache lookup also hashed the 3 MB `zrust-codegen` executable for the process salt,
which made a native hit on a small unit dearer than compiling it. Both digests are now remembered in the cache under
the `stat` stamps of the files they came from (`docs/ZRMIR.md` §8.1, "Remembered salts"); the keys are unchanged.

## A/B

One `zrust-codegen` process per run, `ZRUST_BACKEND=auto`, one thread, the two CGUs of
`tests/zjit-refusals/isb_collision.rs` (native: CGU 0, 29 KB; fallback: CGU 1, 34 KB, which zjit refuses). A is main
at f7a7b93, B is this change; both `-Doptimize=ReleaseFast`. 40 rounds, A and B alternating in each round, warm
caches primed twice before the first round. Milliseconds; the last column is the median of the paired differences.

| Case | A p50 / p95 | B p50 / p95 | B − A |
|---|---:|---:|---:|
| Native, no cache | 6.34 / 16.91 | 6.06 / 13.18 | −0.06 |
| Native hit | 8.05 / 12.00 | 6.62 / 12.09 | −1.94 |
| Fallback, no cache | 25.98 / 36.81 | 26.11 / 31.68 | −0.00 |
| Fallback hit | 27.12 / 33.09 | 6.83 / 13.21 | −19.48 |

Objects are byte-identical between a cold build and a warm hit (`tests/support/salt-memo.sh`,
`tests/support/cache-provider-segregation.sh`). A native hit now costs about what compiling the unit natively without
the cache does; the rest is the clone and its timestamps. Without the cache nothing changes.

Host: Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1, shared with other builds (load average 50 to 107 during the
runs, so the p95 column is noisy). Raw samples: `salt-memo-raw.json` (keys `case/cache/A|B`). Script: the
`ab_salt.py` loop, a plain alternation of `subprocess.run` timings, kept with the raw data outside the repository.

## What this does not change

- Elsewhere than macOS the LLVM salt is still computed by loading LLVM; only the executable's memo applies there.
- With a `DYLD_` variable set, the LLVM salt is computed by loading.
- The first build after installing ZRust computes and remembers both salts; files younger than two seconds are not
  remembered at all.
- The other half of the profile, the wait for `zrust-codegen` inside `codegen_crate` while rustc's own LLVM runs
  alongside dependency-graph serialization, is T40.2.
