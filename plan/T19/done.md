# T19. Quick build-speed fixes from the profile of the tokio build — done

A clean build of tokio's tests, before (`main` at `cc9ae6e`) and after, interleaved, median of six runs each
(`scripts/bench_tokio.py --runs 3` twice, macOS arm64, 16 cores, a machine shared with other work at a load of 6–50):

| | build, s | CPU, s | final target, MB |
| --- | ---: | ---: | ---: |
| stock rustc 1.100.0 (3 runs) | 29.4 | 178.5 | 2,386.5 |
| stock nightly (3 runs) | 28.2 | 183.6 | 2,328.1 |
| ZRust before | 35.3 | 240.8 | 1,964.9 |
| ZRust after | 32.5 (−8%) | 217.2 (−10%) | 1,983.8 |

All 1,607 tests of the 190 test binaries pass with ZRust after (and with stock nightly); in the runs of stock 1.100.0
and of ZRust before, `net_unix_pipe` hit the 5-minute timeout of the script under that load (1,591 counted), a
test that passes in every other run.

## What changed, one commit each

1. `zrust-codegen` reads `magic` and `version` where a canonical file has them (`canonicalHeader` in
   `src/zrmir/codec.zig`) instead of a `skipValue` pass over the whole file, and a build only decodes and validates
   (`zrmir.load`); `--check` still re-encodes. rt_common's 178 units: 9.7 → 8.4 CPU-s.
2. `LLVMVerifyModule` only with `ZRUST_VERIFY_IR=1`, which `zig build test` sets for every program.
3. `CrateCache` in the shim: type names and `FnAbi`s for the whole crate. 56% of lookups hit; the time it saves is
   within noise (2.25 vs 2.24 s of encoding for rt_common).
5. The shim takes the free jobserver tokens and passes `--threads`; `zrust-codegen` threads take units off a shared
   counter, largest first. Measured before keeping it: 32.8 s / 222 CPU-s against 35.5 s / 231 CPU-s with a thread
   per core (`zrust-cores`).
6. The driver starts the rustc `zig build` found with `rustup which` and `exec`s it; `zig-out/bin/zrust-rustc`
   replaces `scripts/zrust-rustc`.

Also `docs/BENCH_TOKIO.md`: 16 cores (12P+4E); `scripts/bench_tokio.py`: CPU time, `zrust-cores`, `zrust-base`.

## How it was checked

- `zig build test --summary all`: 378/378 steps (run-pass, dump tests, shim and driver tests, unit tests);
  `zig fmt --check src build.zig` clean. CI green on macOS and Linux.
- New tests: the header reader and its refusals, a non-canonical module that a build reads and a check refuses,
  `ZRUST_VERIFY_IR=yes` refused, a build without verification runs, `--threads 0` refused, the thread count the shim
  passes (jobserver, `-j1`, `ZRUST_CODEGEN_THREADS=3`, `=0` refused) seen by a stand-in code generator,
  `zrust-rustc` with `RUSTUP_TOOLCHAIN=stable`, a missing `ZRUST_RUSTC`.

## Left as it was

- Tokens that come free while `zrust-codegen` runs are not taken up; on macOS Cargo's jobserver cannot be read
  without blocking, so the shim takes as many as it reports free, which may wait briefly for one.
- The big costs stay: LLVM's own code generation, JSON ZRMIR, no incremental work products.
