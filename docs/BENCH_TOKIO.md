---
title: "ZRust on tokio: clean-build benchmark"
tags:
  - zrust
  - reference
---

# ZRust on tokio: clean-build benchmark

The same clean build can also be run with [zbmk](https://github.com/pyrlyn/zbmk) and drawn with [pyrlyn-charts](https://github.com/pyrlyn/benchcharts); see [benchmarks/ZBMK.md](benchmarks/ZBMK.md). The numbers in this document still come from `scripts/bench_tokio.py`.

ZRust builds tokio's whole test build, every dependency, build script and proc macro included, and all
1,607 tests of its 190 test binaries pass. This page compares the build with stock rustc's.

## What was measured

- tokio at `0dfdc6ac20029a0c0271626379504318d4f1c7f2`, its sources untouched.
- One command for every variant, from an empty target directory, with Cargo 1.100.0:

  ```sh
  cargo test -p tokio --features full --lib --tests --no-run
  ```

- Only the compiler Cargo runs (`RUSTC`) differs:

  | variant | `RUSTC` |
  | --- | --- |
  | stock rustc 1.100.0 | the stable toolchain's rustc, LLVM backend: the baseline |
  | stock nightly | `nightly-2026-11-24`'s rustc, LLVM backend: the frontend ZRust runs on |
  | stock nightly, line tables only | the same with `CARGO_PROFILE_DEV_DEBUG=line-tables-only`, all the debug info ZRust emits yet |
  | ZRust | `zig-out/bin/zrust-rustc` (`scripts/zrust-rustc` before T19): the pinned nightly with ZRust as its code generator |

- Cargo's default `dev` profile: incremental on, full debug info requested.
- Build time is the wall time of the command. The target size is the largest the directory reached while the build
  ran (sampled every 2 s) and its size at the end, in SI megabytes of allocated blocks (`du -sk` × 1024 / 10^6), as in
  the earlier D2 benchmark.
- Three runs of each variant, interleaved, median reported. After the last run every test binary was run from the
  package directory (`tokio/`) with a timeout per binary.
- macOS arm64 (Apple M3 Max), 16 cores (12P+4E), on 29 November 2026. The machine was shared with other work, so single runs vary by up to a
  third; the medians are what to compare.

Command:

```sh
scripts/bench_tokio.py --tokio ~/src/tokio --out ~/bench-out --runs 3 --test
```

## Results

Medians of three runs; the percentages are against stock rustc 1.100.0.

| variant | build, s | vs stock | peak target, MB | vs stock | final target, MB | files |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| stock rustc 1.100.0 | 25.2 | — | 2,385.4 | — | 2,385.4 | 25,211 |
| stock nightly | 28.3 | +12.3% | 2,329.0 | −2.4% | 2,329.0 | 25,155 |
| stock nightly, line tables only | 22.8 | −9.5% | 1,753.7 | −26.5% | 1,753.7 | 25,155 |
| **ZRust** | **34.2** | **+35.7%** | **2,016.5** | **−15.5%** | **1,966.4** | 13,993 |

Every run:

| variant | run 1 | run 2 | run 3 |
| --- | --- | --- | --- |
| stock rustc 1.100.0 | 25.2 s, 2,382.3 MB | 27.0 s, 2,385.8 MB | 25.2 s, 2,385.4 MB |
| stock nightly | 28.3 s, 2,329.1 MB | 27.1 s, 2,329.0 MB | 33.6 s, 2,313.4 MB |
| stock nightly, line tables only | 21.4 s, 1,753.7 MB | 22.8 s, 1,752.6 MB | 27.2 s, 1,755.3 MB |
| ZRust | 34.2 s, 1,966.4 MB | 30.6 s, 2,016.5 MB | 43.5 s, 2,048.2 MB |

Tests after the third run:

| variant | binaries | passed | failed | binaries timed out |
| --- | ---: | ---: | ---: | --- |
| stock rustc 1.100.0 | 190 | 1,591 | 0 | `net_unix_pipe` |
| stock nightly | 190 | 1,607 | 0 | |
| stock nightly, line tables only | 190 | 1,607 | 0 | |
| ZRust | 190 | 1,607 | 0 | |

`net_unix_pipe`'s `fifo_multiple_writes` hangs now and then on macOS with stock rustc as well; it passed with ZRust.

## Reading the numbers

- **Speed.** ZRust builds tokio's tests 36% slower than stock rustc 1.100.0, 21% slower than the nightly it shares
  the frontend with, and 50% slower than that nightly with the same debug info (line tables). Where the time goes
  is what T15 measured on smaller crates: the shim writes every codegen unit out as JSON one after another, and
  the code generator decodes it again (the binary ZRMIR in the roadmap).
- **Size.** The target directory is 15% smaller than stock rustc's, but for the wrong reasons: ZRust emits line
  tables only, and it hands rustc no work products, so the incremental directories keep no object files (hence
  the 44% fewer files). Against stock rustc with line tables only, the fair comparison, ZRust's target is 15%
  larger.
- **Incremental rebuilds** reuse nothing of ZRust's code generation yet: every rebuilt crate compiles all its units.
  A clean build, what this page measures, is not affected.

## What tokio needed

The first build stopped at these, each now compiled (T17):

- SIMD vectors passed by value and the `simd_*` intrinsics (`memchr`, `getrandom`, `rustix`);
- calls of C-variadic functions (`libc`'s `fcntl` in a build script) and of `llvm.*` intrinsics;
- `saturating_add`/`saturating_sub`, `ptr_mask`;
- a constructor of another crate used as a function (`Result::Err` as `FnOnce`);
- `assert_zero_valid` and `assert_mem_uninitialized_valid` (`mem::zeroed`);
- comparing wide pointers (`Arc<str>`, `*const dyn Trait`);
- `size_of_val` of a struct that ends with an unsized field, `#[repr(packed)]` ones too (ZRMIR version 9 carries
  the packing);
- coroutines (every `async fn`): built unresumed, their states as variants, their captured fields;
- a trait object passed by value to a method called through its vtable (calling a `Box<dyn FnOnce()>`).

`tests/run-pass/tokio_needs.rs` exercises each of them against stock rustc.

## After T19

The quick fixes of T19 (header read in place, no verifier and no canonical check in builds, a shim cache, the
jobserver, `exec` of the pinned rustc by path), measured against `main` before them with the variant `zrust-base`,
interleaved, median of six runs each (three for stock), CPU time recorded too:

| variant | build, s | CPU, s | final target, MB |
| --- | ---: | ---: | ---: |
| stock rustc 1.100.0 | 29.4 | 178.5 | 2,386.5 |
| stock nightly | 28.2 | 183.6 | 2,328.1 |
| ZRust before T19 | 35.3 | 240.8 | 1,964.9 |
| ZRust after T19 | 32.5 | 217.2 | 1,983.8 |

The load of the machine went from 6 to 50 during these runs, so single builds ranged from 28.8 to 47.4 s; CPU time
varies far less and is the better measure of the change (−10%). All 1,607 tests pass after T19.

```sh
scripts/bench_tokio.py --tokio ~/src/tokio --out ~/bench-out --runs 3 --test --base ~/zrust-main stock nightly zrust-base zrust
```

## zjit (T18)

Since T18 an unoptimized unit goes through zjit when zjit can compile it ([`ZJIT.md`](ZJIT.md)), and through LLVM
otherwise. The same tokio test build, on the same machine on 29–30 November 2026:

- `scripts/bench_tokio.py --runs 3 --test stock zrust` with the default `ZRUST_BACKEND=auto`: every build succeeded,
  and after the third all 1,607 tests of the 190 test binaries passed, as with stock rustc 1.100.0.
- One build with `ZRUST_ZJIT_VERBOSE=1`: of 11,561 codegen units zjit compiled 1,714 (14.8%), LLVM the other 9,847.
  The reasons zjit gave: a call that may unwind 4,935 (Cargo builds tests with `panic=unwind`, and zjit writes no
  unwind tables), returning a value in memory on AArch64 2,387, returning a pair of scalars 2,197, an intrinsic 182,
  a `cast` pass mode of mixed registers 89, a thread-local static 22, other 35.
- Clean builds on top of T19, the three variants interleaved (stock, ZRust with `ZRUST_BACKEND=llvm`, ZRust with
  the default), three rounds, wall time and CPU time (user + system of every process, `/usr/bin/time -p`). The
  machine was shared, with a load average of 30 to 36:

  | variant | wall, s (runs) | wall, median | CPU, s (runs) | CPU, median |
  | --- | --- | ---: | --- | ---: |
  | stock rustc 1.100.0 | 31.1, 32.6, 25.8 | 31.1 | 190.3, 191.7, 184.4 | 190.3 |
  | ZRust, LLVM only | 41.6, 30.2, 30.1 | 30.2 | 232.2, 228.6, 223.6 | 228.6 |
  | ZRust, zjit with LLVM fallback | 34.0, 28.3, 31.0 | 31.0 | 235.6, 225.7, 220.6 | 225.7 |

zjit saves about 1% of CPU time against LLVM alone, less than the runs vary: **no measurable speed-up**. With one
unit in seven on zjit, mostly small ones, and the JSON of every unit still written and decoded, the code generator is
not where this build spends its time. The units zjit takes are compiled without line tables.

## zjit (T20)

T20 lowers what zjit gained in pyrlyn/zjit#88, #89, #94 and #95: landing pads and unwind tables, results in memory
and in two registers, indirect and virtual calls, stack arguments, 128-bit integers, line tables and thread-local
storage ([`ZJIT.md`](ZJIT.md)). The same tokio test build, on the same machine on 30 November 2026:

- One build with `ZRUST_ZJIT_VERBOSE=1`: of 11,561 codegen units zjit compiled 10,503 (90.8%, against 14.8% after
  T18), LLVM the other 1,058. The reasons zjit gave: an intrinsic 569 (atomics 483: `atomic_xsub`, `atomic_fence`,
  `atomic_xadd`, `atomic_load`, `atomic_or`; saturating arithmetic 43, `raw_eq` 16, `arith_offset` 15, `bswap` 6,
  `simd_eq` 5, `ptr_mask` 1), a `cast` pass mode of mixed registers 282 (mostly `Poll<RestoreOnPending>`), a register
  live into a landing pad 124, an LLVM intrinsic 32 (`llvm.aarch64.isb`), a SIMD or other non-scalar value passed
  directly 26, other 25 (C-variadic functions 8, 128-bit integers where zjit has no ABI for them 7, `#[used(linker)]`
  5, narrow stack arguments on Apple's AArch64 5). Before thread-local storage (#95) zjit compiled 10,447 units and
  refused 62 for `thread_local_ref` and thread-local statics; none is refused for them now. All 1,607 tests of the
  build pass.
- Clean builds, the three variants interleaved (stock, ZRust with `ZRUST_BACKEND=llvm`, ZRust with the default),
  three rounds, wall time and CPU time (user + system of every process, `/usr/bin/time -p`); the load average was
  up to 37 at the end:

  | variant | wall, s (runs) | wall, median | CPU, s (runs) | CPU, median |
  | --- | --- | ---: | --- | ---: |
  | stock rustc 1.100.0 | 23.4, 24.5, 24.7 | 24.5 | 159.4, 160.2, 159.6 | 159.6 |
  | ZRust, LLVM only | 29.3, 30.4, 29.6 | 29.6 | 197.9, 192.7, 196.8 | 196.8 |
  | ZRust, zjit with LLVM fallback | 23.9, 22.4, 27.6 | 23.9 | 169.4, 169.6, 168.8 | 169.4 |

With nine units in ten on zjit the build takes 13.9% less CPU time and 19.3% less wall time than with LLVM alone,
and its wall time is 2.4% below stock rustc's (CPU time 6.1% above). CPU time varies by under 1% between runs of a
variant; wall time by up to 5 s (the third zjit run), so the wall times are less certain than the CPU times.

## Every zjit refusal (T21)

With `ZRUST_ZJIT_VERBOSE=2` (T21, [`ZJIT.md`](ZJIT.md#every-refusal-of-a-unit)) the same build lists every refusal of
the units zjit leaves to LLVM, not only the first; `scripts/zjit_coverage.py` sums them up. One build on 30 November
2026, same tokio commit and machine, read by `scripts/zjit_coverage.py < build.log`:

- 11,561 units, 10,503 on zjit (90.8%) and 1,058 on LLVM, as after T20: the report changes nothing it reports on.
- 7,601 refusals in those 1,058 units. 926 units have one reason, 103 two, 18 three, 10 four, 1 five.
- By reason (atomic and SIMD intrinsics one reason each): the units that have it, its refusals, the units it alone
  keeps on LLVM, and zjit's share with it fixed:

  | reason | units | refusals | alone | share if fixed |
  | --- | ---: | ---: | ---: | ---: |
  | atomic intrinsics | 511 | 4,550 | 449 | 94.7% |
  | `cast` pass mode (3-, 5- and 6-byte integers, reported as "registers of mixed kinds") | 336 | 724 | 270 | 93.2% |
  | a register live into a landing pad | 125 | 1,015 | 90 | 91.6% |
  | a SIMD value passed directly | 40 | 533 | 6 | 90.9% |
  | `saturating_sub` | 39 | 48 | 16 | 91.0% |
  | `llvm.aarch64.isb` | 37 | 37 | 30 | 91.1% |
  | `arith_offset` | 26 | 58 | 6 | 90.9% |
  | `saturating_add` | 25 | 121 | 15 | 91.0% |
  | SIMD intrinsics | 22 | 292 | 0 | 90.8% |
  | C-variadic calls | 19 | 96 | 6 | 90.9% |
  | `raw_eq` | 18 | 36 | 16 | 91.0% |
  | a 128-bit integer zjit has no lowering for | 12 | 35 | 5 | 90.9% |
  | `bswap` | 8 | 36 | 6 | 90.9% |
  | a narrow integer on the stack (Apple's AArch64) | 5 | 11 | 5 | 90.9% |
  | `#[used(linker)]` static | 5 | 5 | 5 | 90.9% |
  | `ptr_mask` | 2 | 2 | 1 | 90.9% |
  | `ctpop` of a 128-bit integer | 1 | 2 | 0 | 90.8% |

- Reasons fixed together (`--fixed`): the `cast` pass modes alone 93.2%; with the intrinsics zrust can build from
  what zjit has (saturating arithmetic, `raw_eq`, `arith_offset`, `bswap`, `ptr_mask`) and the 128-bit integers, all
  without a change to zjit, 93.9%; with atomics on top, 98.0%.
- Every `cast` pass mode a signature refuses (the snippet names its unit) is an integer of 3, 5 or 6 bytes with no
  prefix and no offset: none mixes integer and float registers.

## Toward 15 s (zjit-build-15s)

The same command as above (`cargo test -p tokio --features full --lib --tests --no-run`, tokio 0dfdc6ac, a fresh
target directory each run), on the same Apple Silicon machine, ZRust at origin/main `e6a0bf1` against this branch. Wall
and CPU (user + sys of every process of the build) are medians of three runs; the load average of that machine
varied from 10 to 35 during the runs (Spotlight and other agents), so the three runs of every variant were
interleaved round by round. Sources: 11.94 MB.

| Variant | Wall, s (runs) | CPU, s | Target, MB | × sources |
| --- | --- | ---: | ---: | ---: |
| main | 20.8 (19.5, 20.8, 24.1) | 172.7 | 1925 | 161× |
| branch, clean-build settings (`zrust-clean`) | 15.9 (14.8, 15.9, 17.8) | 129.7 | 1144 | 96× |
| + debug-speed (`zrust-debug-speed`) | 17.4 (14.6, 17.6, 17.4) | 127.6 | 662 | 55× |
| + `std` linked dynamically (`zrust-dynamic`) | 16.4 (13.1, 16.4, 19.0) | 127.6 | 578 | 48× |
| clean-build settings, warm object cache | 16.2 (16.2, 16.1, 16.2) | 128.3 | 1144 | 96× |

Each change on its own, in an earlier series against main (median of three, same command):

| Change | Wall, s | CPU, s | Target, MB |
| --- | ---: | ---: | ---: |
| main | 23.4 | 176.4 | 1926 |
| `CARGO_INCREMENTAL=0` | 20.0 | 160.8 | 1142 |
| `SDKROOT` set | 21.4 | 177.6 | 1925 |
| `-Z threads=8` | 21.2 | 191.3 | 1926 |
| `-C debuginfo=0` | 23.5 | 184.6 | 1440 |
| `-C debuginfo=0 -C link-arg=-Wl,-S,-x` | 24.6 | 185.2 | 1331 |
| `-C prefer-dynamic` | 23.8 | 185.0 | 1819 |
| binary ZRMIR over a pipe | 16.8 | 148.6 | 1915 |
| binary ZRMIR over a pipe, `CARGO_INCREMENTAL=0` | 15.1 | 146.5 | 1136 |

zjit's share of the units of the build (`ZRUST_ZJIT_VERBOSE=2`, `scripts/zjit_coverage.py`): 50.4% on main, 90.6% on
the branch (atomics, odd-sized integers, over-aligned locals, saturating arithmetic, `raw_eq`, `arith_offset`). What is
left: `llvm.aarch64.isb` (29 units), arguments passed directly that are not scalars (29), C-variadic calls (12),
128-bit integers (8), SIMD (6), narrow integers on the stack (5), statics the linker must keep (5).

Reading the numbers:

- No incremental compilation is the largest single setting: a clean build has no use for its cache, which writes
  about 780 MB. `SDKROOT` saves rustc's `xcrun` per link, within the noise here. `-Z threads=8` costs CPU on this
  build (the crates already fill the cores) and is not kept.
- Without debug info, macOS keeps no object files for the debugger (rustc leaves them next to the executables when
  debug info lives in them), which is most of the 480 MB `zrust-debug-speed` saves. Unwind tables stay: tests catch
  panics (`#[should_panic]`, `catch_unwind`).
- The object cache saves CPU (about 10 s) but not wall time: code generation is no longer on the critical path; the
  frontend of tokio and the links of the 144 test executables are.
- The 144 test executables are 388 MB of the 578: each holds its own copy of tokio and its dependencies. Sharing them
  needs tokio built as a dylib, which needs tokio's manifest changed; not done.

### Steps 6 and 7: shared artifacts and the opt-in modes

Same command and machine, ZRust at `a092214`, three runs of each variant interleaved round by round
(`scripts/bench_tokio.py --runs 3 zrust-clean zrust-prebuilt zrust-harness zrust-jit`). Load average 13 to 18 during
the runs. Wall and CPU are medians.

| Variant | Kind | Wall, s (runs) | CPU, s | Target, MB |
| --- | --- | --- | ---: | ---: |
| main (from the table above) | cold | 20.8 | 172.7 | 1925 |
| `zrust-clean` | cold, the clean benchmark | 16.3 (17.2, 15.0, 16.3) | 130.3 | 1144 |
| warm object cache (from the table above) | warm | 16.2 | 128.3 | 1144 |
| `zrust-prebuilt`: dependencies in a shared build directory (step 6) | warm deps | 12.1 (12.1, 13.4, 11.8) | 101.2 | 0 (+ shared build dir) |
| `zrust-jit`: JIT mode, no linking (step 7) | opt-in | 12.7 (12.7, 12.3, 13.1) | 95.4 | 349 |
| `zrust-harness`: 8 test crates instead of 189 (step 7) | opt-in | 10.1 (13.1, 10.1, 10.1) | 72.4 | 591 |

- **Prebuilt dependencies** (`CARGO_BUILD_BUILD_DIR` shared by every run, `cargo clean -p tokio` before each): tokio,
  its 189 test crates and the links are built again; the crates from crates.io are not. The target directory itself
  stays empty under `--no-run`, because the intermediate artifacts all live in the build directory (1,091 MB here,
  shared). This is the shared artifact cache across target directories that Cargo offers today. The frontend cache
  ([`FRONTEND_CACHE.md`](FRONTEND_CACHE.md)) is the zrust-level version of it.
- **JIT mode** ([`ZJIT.md`](ZJIT.md#jit-mode-opt-in)): no test executable is linked. 186 of the 190 test executables
  passed, with 1,584 tests. The 4 others (`net_bind_resource`, `process_issue_2174`, `process_stdin_shutdown`,
  `task_blocking`) aborted on a panic that crossed zjit frames of several objects of tokio. Since T41 the runner
  works around the JITLink bug behind it, and all 190 pass (see Unwinding there).
  Every run of a test pays the JIT link, which this table does not count. The target directory is 349 MB, because
  the launchers replace 144 linked executables.
- **Single harness** (`scripts/single_harness.py`): the integration tests become modules of 8 test crates, built
  in one Cargo together with tokio's unit tests. In one process the tests share panic hooks, the working directory
  and global metrics, so a few tests that assume a process of their own fail. That is why it is opt-in.

### What the object cache itself costs (T22.3)

The 274 code generator runs of the clean tokio test build (1,034 objects, 281 MB), captured and replayed one after
another: main at `db70a38` against T22.3, alternating, three passes each. Sums over the runs, medians; load average
11 to 20.

| Replay | | Wall, s (passes) | CPU, s | Peak RSS, MB |
| --- | --- | --- | ---: | ---: |
| no cache | main | 15.73 (15.73, 15.44, 16.30) | 17.73 | 271.3 |
| | T22.3 | 15.83 (16.30, 15.83, 15.68) | 17.81 | 261.4 |
| storing into an empty cache | main | 30.86 (30.28, 31.46, 30.86) | 21.47 | 319.3 |
| | T22.3 | 16.93 (17.19, 16.93, 16.34) | 18.81 | 264.7 |
| every object from the cache | main | 12.39 (12.39, 12.92, 11.19) | 4.81 | 115.3 |
| | T22.3 | 14.75 (14.77, 14.75, 13.50) | 4.53 | 112.3 |

Storing now costs 1.1 s of wall time and 1.0 CPU s over no cache, where it cost 15.1 s and 3.7. The warm passes do
not tell the two apart: three more of each gave 14.75, 14.58 and 15.77 s for main and 16.31, 13.11 and 12.44 s for
T22.3. One run at a time, five times each and twice over, the warm cache is faster with T22.3: 129 to 89 ms for a
crate of 16 objects, about 80 to 60 ms for one of 5, about 45 to 40 ms for one of 2.

What the time went to:

- **Copies.** An object was stored by opening the file just written, writing it again under a temporary name and
  renaming that, and taken from the cache the same way. On the Mac of this benchmark an antivirus with an on-access
  scanner checks a file just written when it is next opened (2 to 3 ms) and a Mach-O file when it is renamed (3 ms):
  the same steps on the same files outside zrust take 6.5 to 8 ms for an object copied in and 3.4 to 4.9 ms for one
  copied out, against 0.1 to 0.3 ms for a clone (clonefile(2)). A sample of a storing run showed the same two calls:
  of 579 busy samples 89 were under `Io.Dir.copyFile`, all but a few of them in `openat` and `renameat`, and 3 in the
  copy itself. A machine
  without a scanner pays less for a copy, but still writes 281 MB twice. T22.3 clones (`docs/ZRMIR.md` §8.1).
- **Trimming.** Every process that stored anything walked the whole cache, a `stat` for each entry: 10 ms of CPU with
  the 1,034 entries of this build, and 161 to 178 ms of wall time (136 to 153 ms of CPU) for the whole run with 35,000 entries,
  which is a default cache three quarters full. With T22.3 the first process to store in a minute walks (265 ms there) and the
  others do not (37 to 45 ms for the whole run).
- **Loading libLLVM.** What is left, and the floor of a build from a warm cache: `zrust-codegen --version` takes 20 ms
  of CPU and 23 ms of wall time, and so does an empty C program linked to libLLVM (20.1 and 24 ms, against 1.8 and
  3.3 ms without it). The library is 153 MB with 687 initializers, and every process loads it whether or not a unit
  goes to LLVM: 5.5 CPU s and 6.3 s of the 274 launches of this build, with or without the cache. Not changed here;
  `ideas.md` has the ways out.

The whole clean tokio test build, measured as the baseline is: main against T22.3, alternating, three builds of each
with no cache, with an empty one and with a full one. Medians; load average 20 to 49.

| Build | | Wall, s (builds) | CPU, s | Peak RSS, MB |
| --- | --- | --- | ---: | ---: |
| no cache | main | 18.53 (20.00, 18.02, 18.53) | 129.87 | 628.8 |
| | T22.3 | 16.78 (16.78, 17.25, 15.58) | 127.20 | 628.9 |
| storing into an empty cache | main | 16.86 (22.06, 15.96, 16.86) | 133.28 | 627.7 |
| | T22.3 | 16.68 (16.68, 18.34, 16.05) | 131.36 | 628.7 |
| every object from the cache | main | 15.51 (19.21, 14.64, 15.51) | 113.96 | 648.8 |
| | T22.3 | 16.28 (16.67, 15.59, 16.28) | 115.45 | 629.1 |

A whole build does not tell the two apart. cargo runs many rustc processes at once, so what a storing process waited
is spread over work that goes on anyway, and under this load builds of the same tree differ by more (4 to 6 s of wall
time, 6 to 11 CPU s) than T22.3 saves. What the table does show is what the cache is worth to a build: a full one
takes 12 to 16 CPU s off, which is the code generator's share, and filling it costs 3 to 4. Peak RSS is that of the
largest rustc process, which the cache does not touch.

Not measured: a Mac without a scanner, where the copies cost less than here.

To see it: `ZRUST_CACHE_VERBOSE=1` prints the hits and misses of each process; `zig test src/object_cache.zig`
(`mise run test-object-cache`) runs the unit tests of the cache, clones and the interval between trims among them.

### Step 8: the frontend cache (planned, step 1 done)

Design: [`FRONTEND_CACHE.md`](FRONTEND_CACHE.md). The cache is zrust's own crate-level cache, one level above
`-C incremental` and `ZRUST_OBJECT_CACHE`. A crate invocation whose key (sources, flags, environment, toolchain,
zrust and the keys of its dependencies) has been built before is restored without running rustc. Step 1 is done:
fingerprints and the dependency graph with SCC keys and dirty sets (`src/frontend_cache.zig`, 8 tests in
`zig build test`). Next: the inputs of a rustc invocation (dep-info, flags), then whole-crate hits.

### Steps 9-11: target size and build settings (planned)

These steps come from general knowledge of where a Cargo target directory grows, and from the tokio measurements
above. They will be refined with the target-growth analysis of the zbmk project (zbmk's `docs/TARGET_SIZE.md`),
which is still running. None of them changes zrust's code generator. They are settings and tooling that zrust
recommends, measures with `scripts/bench_tokio.py` (3 interleaved runs, load noted) and, where it can, applies
for the user.

#### Step 9: Cargo profile settings that shrink the target

Measure each setting on its own and in combination, for the dev, test and release profiles:

- `strip = "debuginfo"` / `"symbols"` and `debug = 0` or `"line-tables-only"`. On macOS, debug info also keeps the
  object files next to the executables: about 480 MB of tokio's 1144 MB (`zrust-debug-speed`).
- `codegen-units`: fewer units mean fewer, larger objects and less duplicated generic code, but less parallelism.
  With zjit, units are cheap to compile, so the wall-time cost is lower than with LLVM. That is the trade-off to
  measure.
- `lto = "thin"` / `"fat"` / `"off"`: smaller final executables in release, more link time. zrust runs LTO through
  LLVM, so zjit units do not take part. Measure whether a release profile with LTO is still faster than stock.
- `panic = "abort"`: no unwind tables and no landing pads, so smaller objects and faster code generation (zjit
  refuses fewer units: registers live into landing pads are one of its refusals). **Constraint:** the test harness
  needs unwinding. `#[should_panic]` and `catch_unwind` do not work under `panic = "abort"`, and Cargo ignores the
  setting for the `test` and `bench` profiles. So this is for `release`/`dev` binaries only, never for test builds.
- `incremental = false` for clean and CI builds (already `zrust-clean`; saves about 780 MB on tokio).

Benefit for zrust: a documented, measured profile for a fast, small dev build, plus the release profile zrust
recommends, with each setting's effect on wall time, CPU and target size.

#### Step 10: `.cargo/config.toml` for zbmk-like projects (small Rust CLIs)

A small CLI has few dependencies and one or two binaries. Its build is dominated by dependencies the first time and
by the link afterwards. A recommended `.cargo/config.toml`, measured on zbmk once its analysis is in:

- `[build] rustc = "zrust-rustc"` (or `RUSTC`), and `build-dir` (`CARGO_BUILD_BUILD_DIR`) shared across checkouts
  and worktrees, so dependencies are built once per machine (step 6).
- `[profile.dev] debug = "line-tables-only"`, `incremental = false` for one-off builds, and `split-debuginfo =
  "unpacked"` on macOS (no `dsymutil`).
- `[profile.dev.package."*"] opt-level = 1` (or `debug = false`) for dependencies: smaller and faster when the CLI
  is run during development, at a one-time cost.
- `[profile.release] strip = true, lto = "thin", codegen-units = 1, panic = "abort"` for the shipped binary (no
  tests run against it).
- `[env] SDKROOT` on macOS, so rustc does not run `xcrun` for every link.

Benefit for zrust: a ready-made config that makes zrust the default for such projects, with measured gains for a
small CLI, which has a different profile from tokio's 190 test crates.

#### Step 11: caching, and leaving out targets and features that are not needed

- **Build only what is used:** `cargo test --lib --tests` without examples and benches; `--no-default-features` plus
  only the needed features (tokio `full` pulls in every feature of its dependencies); `cargo hack`-style feature
  pruning reports for the user's own crates. Every feature left out is code that is neither compiled nor stored.
- **Exclude what never runs:** test targets with `test = false`/`doctest = false` where a crate has no tests;
  doctests built in one process (`-Zdoctest-...`/merged doctests, edition 2024).
- **Caching:** the shared build directory (step 6), the frontend cache (step 8) and `ZRUST_OBJECT_CACHE`, with a
  size limit and cleanup policy. Each artifact is stored once and hard-linked or cloned into target directories, so
  it is not copied into every one (`docs/FRONTEND_CACHE.md` §4-5).
- **Cleaning:** a `zrust cache stats/clean` command, and guidance on `cargo sweep`-like trimming of stale artifacts
  in long-lived target directories, the main source of target growth over time.

Benefit for zrust: less to build and less to store on every build, and a target directory that does not grow
without bound across branches and toolchain updates.

## Variant names once for a module (T22.4)

The binary form wrote the name of an enum's variant at every use. From version 10 of the format a module numbers the
variants it uses and names each one once (`docs/ZRMIR.md` §1.3). Main at `db70a38` against T22.4, alternating, median
of 3 with the three in brackets; M3 Max, load average 12 to 38.

| | main | T22.4 | |
| --- | ---: | ---: | ---: |
| Stream to the code generator, clean tokio test build (274 runs) | 550.1 MB | 409.9 MB | -25.5% |
| Stream of `rt_common`, the largest unit | 89.2 MB | 68.6 MB | -23.2% |
| Code generator alone on `rt_common`, 1 thread: CPU, s | 1.76 (1.76, 1.76, 1.77) | 1.71 (1.71, 1.71, 1.70) | -2.8% |
| the same: peak RSS, MB | 195.0 | 175.3 | -10.1% |
| The 274 code generator runs replayed, 4 threads each: CPU, s, sum | 16.62 (16.66, 16.61, 16.62) | 16.30 (16.50, 16.30, 16.23) | -1.9% |
| the same: largest peak RSS of a run, MB | 260.9 (260.9, 260.9, 260.9) | 243.3 (242.3, 243.3, 243.3) | -6.7% |
| rustc on `rt_common`, 1 codegen thread: CPU, s | 4.97 (4.97, 5.32, 4.85) | 4.91 (4.76, 5.06, 4.91) | noise |
| the same: peak RSS, MB | 517.2 (522.0, 517.2, 517.0) | 518.0 (515.4, 518.0, 518.0) | none |
| Clean tokio test build: wall, s | 20.63 (19.05, 21.92, 20.63) | 19.40 (19.88, 19.40, 17.04) | noise |
| the same: CPU, s | 127.79 (126.38, 127.79, 130.06) | 128.44 (128.44, 129.51, 126.55) | noise |
| the same: peak RSS, MB | 648.2 (628.2, 659.1, 648.2) | 628.7 (638.1, 628.7, 628.1) | noise |

The replay of the 274 runs gives every run 4 threads (measured apart, at a load average of 7 to 9). A captured command
line has the number of threads rustc's job server allowed that time, which differs from one build to the next:
`rt_common` had 4 in the capture of main and 1 in the capture of T22.4, and a run with more threads holds more units at
once. Replayed as captured, the largest peak read 227.7 MB against 260.9, which compared two thread counts.

What it buys is memory in the code generator, which keeps the bytes of a unit for as long as it compiles the unit (the
strings of the module point into them): `rt_common` peaks 19.7 MB lower, which is what its stream shrank by. The CPU
gain is small: a variant is read by a table lookup instead of a match of its name, and a quarter less goes through the
pipe and through the hash of the object cache. A whole build does not show it. rustc's own peak does not move, so it is
reached elsewhere than where the shim holds the encoded unit. The 14 smallest of the 274 streams grew, by at most 396
bytes: a unit that uses a variant once now also writes the name of its enum.

The object files are the same: 1,201 of the 1,204 of a clean tokio test build are byte-identical to main's, and the
other three are the probe crates `autocfg` compiles, which it names differently in every build.

To see it: the unit tests of both sides (`zig build test`; `zig test src/zrmir.zig` for the reader and the writer in
Zig, `cargo test --release` in `shim/` for the writer in Rust) write the same small sequences and expect the same
bytes. On real modules: `zrust-codegen --check` reads a binary module and writes it again to compare, and it passes
all 1,034 modules of the streams captured from the tokio build, so the writer in Zig gives the bytes the writer in Rust
gave. `ZRUST_KEEP_ZRMIR=1` still keeps the units as JSON, which did not change.

## A subprogram's linkage name by reference, no type names (T22.5)

From version 11 of the format a subprogram refers to the symbol that has its mangled name where the module has one, and
a build sends no name for a type: `zrust-codegen` writes the placeholder itself in a message that names the type
(`docs/ZRMIR.md` §2, §9). Main at `db70a38`, T22.4 and T22.5 on top of it, alternating, median of 3 with the three in
brackets (of 9 for rustc on `rt_common`, with the lowest and the highest); M3 Max, load average 7 to 48.

| | main | T22.4 | T22.5 | to T22.4 |
| --- | ---: | ---: | ---: | ---: |
| Stream to the code generator, clean tokio test build (274 runs) | 550.1 MB | 409.9 MB | 339.6 MB | -17.2% |
| Stream of `rt_common`, the largest unit | 89.2 MB | 68.6 MB | 55.5 MB | -19.1% |
| Code generator alone on `rt_common`, 1 thread: CPU, s | 1.74 (1.70, 1.74, 1.77) | 1.76 (1.65, 1.76, 1.78) | 1.68 (1.68, 1.64, 1.68) | noise |
| the same: peak RSS, MB | 195.0 | 175.3 | 162.9 | -7.1% |
| The 274 code generator runs replayed, 4 threads each: CPU, s, sum | 16.62 (16.66, 16.61, 16.62) | 16.30 (16.50, 16.30, 16.23) | 16.60 (16.60, 16.34, 16.80) | noise |
| the same: largest peak RSS of a run, MB | 260.9 (260.9, 260.9, 260.9) | 243.3 (242.3, 243.3, 243.3) | 231.8 (231.8, 231.6, 233.0) | -4.7% |
| rustc on `rt_common`, 1 codegen thread: CPU, s | 4.70 (4.52 to 4.78) | 4.66 (4.39 to 4.84) | 4.72 (4.36 to 4.81) | noise |
| the same: peak RSS, MB | 517.0 (513.4 to 520.5) | 518.2 (514.8 to 520.0) | 512.2 (510.0 to 515.0) | -1.2% |
| Clean tokio test build: wall, s | 13.46 (13.43, 13.46, 17.09) | 13.40 (14.02, 13.12, 13.40) | 13.01 (13.01, 16.43, 11.86) | noise |
| the same: CPU, s | 108.26 (106.88, 108.26, 110.22) | 107.56 (107.56, 107.84, 106.56) | 108.52 (108.52, 110.95, 107.19) | noise |
| the same: peak RSS, MB | 643.6 (643.6, 628.8, 652.1) | 626.6 (625.7, 626.6, 635.0) | 638.8 (648.4, 638.8, 628.2) | noise |

What it buys is memory, on both sides of the pipe: the code generator peaks 12.4 MB lower on `rt_common`, about what its
stream shrank by, and rustc 6 MB lower, as the shim holds neither a second copy of the mangled names nor a placeholder
for every type. It buys no time: the bytes that are gone were strings, which the reader takes without copying them, and
the shim looks every subprogram's symbol up where it used to copy a name. The stream is 38.3% smaller than main's.

Main has since taken zjit 0.4.0, T22.1, T22.3 and T22.4 (`3493e6f`). That main and T22.5 merged with it, measured the
same way, load average 22 to 30:

| | main `3493e6f` | T22.5 | |
| --- | ---: | ---: | ---: |
| Stream to the code generator, clean tokio test build (274 runs) | 409.9 MB | 339.6 MB | -17.2% |
| Stream of `rt_common`, the largest unit | 68.6 MB | 55.5 MB | -19.1% |
| Code generator alone on `rt_common`, 1 thread: CPU, s | 1.01 (0.98, 1.01, 1.02) | 0.99 (0.99, 0.98, 1.01) | noise |
| the same: peak RSS, MB | 176.0 | 163.5 | -7.1% |
| The 274 code generator runs replayed, 4 threads each: CPU, s, sum | 12.89 (12.79, 12.89, 12.93) | 13.05 (12.80, 13.06, 13.05) | noise |
| the same: largest peak RSS of a run, MB | 274.9 (274.9, 276.6, 272.9) | 262.4 (279.6, 261.7, 262.4) | -4.5% |
| rustc on `rt_common`, 1 codegen thread: CPU, s | 3.91 (3.82 to 3.99) | 3.93 (3.80 to 3.98) | noise |
| the same: peak RSS, MB | 517.4 (512.8 to 519.2) | 512.9 (510.2 to 515.4) | -0.9% |
| Clean tokio test build: wall, s | 13.79 (14.96, 13.79, 12.98) | 13.57 (14.40, 13.57, 13.24) | noise |
| the same: CPU, s | 107.31 (105.13, 107.97, 107.31) | 106.67 (104.80, 108.61, 106.67) | noise |
| the same: peak RSS, MB | 639.9 (647.8, 639.9, 627.0) | 628.0 (648.4, 625.1, 628.0) | noise |

The same picture on the faster code generator: memory, no time. The largest run of the 274 depends on which units its
four threads hold at once, and one replay of the three peaked above main's. All 1,201 objects the two builds share are
byte-identical.

The object files are the same: 1,201 of the 1,204 of a clean tokio test build are byte-identical to main's, and the
other three are the probe crates `autocfg` compiles, which it names differently in every build. So is what a refusal
says: the placeholder `zrust-codegen` writes is the text the shim used to send, and the shim replaces it with the name
as before (the test `check that no type name placeholder reaches the user` of `zig build test`).

To see it: `zig test src/zrmir.zig` has both forms of a linkage name and a type without a name, in JSON and in the
binary form; `zrust-codegen --check` passes all 1,034 modules of the streams captured from the tokio build. `zig build
test` checks it from end to end, through rustc, the shim and `zrust-codegen`, on `tests/run-pass/linkage_names.rs`,
with and without `-O`:

- `check the linkage names in the debug info of`: in the objects LLVM writes, every function that has code is at the
  symbol its debug info names (`tests/support/linkage-names.sh` reads `llvm-dwarfdump` and `llvm-nm`), and the
  functions the test knows are there: plain, generic, not mangled, and inlined away.
- `check the forms of the linkage names of`: the dump has the `symbol` form for a function of the module and, under
  `-O`, the `text` form for the one rustc inlined.
- `compare the objects with and without the names of types of`: a build and the same build under `ZRUST_KEEP_ZRMIR=1`,
  whose files name every type, write the same objects.
- `send the code generator no placeholder for a type name`: a stand-in for `zrust-codegen` reads a build's stream and
  finds none (45 in the two modules of `hello.rs` before this change).

What is left in the stream: a mangled name that is in a module once is still written in full, and the names of one
crate share long prefixes. A symbol that several units of a crate name is in each of them.

## LLVM on demand (T22.6)

`zrust-codegen` was linked to libLLVM, and loading it is most of what a launch costs. The half that calls LLVM is now a
library of its own, loaded the first time something needs LLVM (`docs/ZRMIR.md` §8.2). Main at `3493e6f` against T22.6,
alternating, median of 3 with the three in brackets; M3 Max, load average 11 to 16, and 11 to 36 for the whole build.

| | main | T22.6 | |
| --- | ---: | ---: | ---: |
| A launch that needs no LLVM (`--help`), 200 launches twice: wall, ms, median | 21.2 (21.2, 21.1) | 4.4 (4.4, 4.5) | -79% |
| the same: CPU, ms a launch | 18.7 (18.8, 18.5) | 2.7 (2.8, 2.6) | -86% |
| A launch that needs LLVM (`--version`): wall, ms, median | 21.3 (21.4, 21.2) | 21.6 (21.7, 21.5) | none |
| the same: CPU, ms a launch | 18.8 (18.9, 18.7) | 18.8 (18.9, 18.7) | none |
| Launches of a clean tokio test build that load libLLVM, of 274 | 274 | 191 | -83 |
| The 274 code generator runs replayed, threads as captured: CPU, s, sum | 12.73 (12.76, 12.73, 12.64) | 11.88 (12.08, 11.88, 11.75) | -6.7% |
| the same: largest peak RSS of a run, MB | 176.0 (175.9, 176.0, 176.0) | 155.5 (155.5, 155.5, 155.5) | -11.6% |
| The 274 runs replayed, 4 threads each: CPU, s, sum | 12.56 (12.65, 12.56, 12.54) | 11.83 (11.91, 11.83, 11.78) | -5.8% |
| the same: largest peak RSS of a run, MB | 276.8 (276.8, 282.8, 273.3) | 255.4 (255.4, 255.2, 258.0) | -7.7% |
| Code generator alone on `rt_common`, 1 thread: CPU, s | 1.04 (1.04, 1.05, 1.01) | 1.03 (1.07, 1.03, 1.03) | none |
| the same: peak RSS, MB | 175.9 (175.9, 175.9, 176.0) | 155.5 (155.5, 155.5, 155.5) | -11.6% |
| rustc on `rt_common`, 1 codegen thread: CPU, s | 4.12 (4.13, 4.05, 4.12) | 4.04 (4.04, 3.95, 4.04) | noise |
| the same: peak RSS, MB | 515.4 (514.5, 518.2, 515.4) | 515.4 (522.5, 515.4, 514.9) | none |
| Clean tokio test build: wall, s | 20.39 (19.87, 22.21, 20.39) | 20.04 (25.28, 19.58, 20.04) | noise |
| the same: CPU, s | 131.16 (125.30, 131.16, 133.08) | 127.20 (128.05, 127.08, 127.20) | noise |
| the same: peak RSS, MB | 628.4 (627.0, 661.9, 628.4) | 644.0 (628.1, 644.0, 648.0) | noise |

Both replays give the two builds the same captured streams and command lines, those of main.

It reaches fewer launches than there are crates without work for LLVM. LLVM compiles a module in 61 of the 274
launches, but it also writes the object of the atomic helpers, which 170 launches need, so 191 still load it and 83 do
not. At 16 ms each that would be 1.3 s of CPU; the replays show 0.7 to 0.85 s. Where the rest goes was not measured
apart. The one known cost on the other side is that a module zjit refuses is decoded twice, once for zjit and once by
the LLVM half, which takes the module as bytes; on `rt_common`, where zjit refuses six modules of seventeen, that does
not show. A whole build does not show the gain either: it is under one percent of its CPU time.

The peak falls for another reason. A module zjit refused stayed decoded, with everything zjit had built for it, while
LLVM compiled it. Now both are freed before the LLVM half starts on the module's bytes, so the peak of the largest run
is 20 MB lower. rustc's own peak does not move.

The object files are the same: all 1,204 of the replayed build are byte-identical to main's.

Left for a later change then, and done since: the atomic helpers without LLVM, expected to take the 191 down to 61
(T25), and a build from a warm object cache, which loaded LLVM at startup for the keys of the cache (`docs/ZRMIR.md`).

To see it: `docs/ZRMIR.md` §8.2, "To see it". The count of launches comes from replaying the captured launches with
`DYLD_PRINT_LIBRARIES=1` and counting those that name `libLLVM`.

## Size of the target directory (T22.7)

`scripts/target_size.py` says what a target directory is made of: bytes by kind of file, by section and link-edit
table of the executables, object files or `.rlib` files, by kind of symbol name, and an estimate of what a
compressing file system would store.

    mise run target-size -- kinds <target dir>
    mise run target-size -- sections <target dir> executables   # or objects, rlibs
    mise run target-size -- names <target dir>
    mise run target-size -- compressible <target dir>

It reads Mach-O, so it is for macOS. With incremental compilation on, the tokio test build takes 1,896 MB with zrust
and 2,272 MB with stock rustc:

| Kind of file | zrust, MB | Stock rustc, MB |
| --- | ---: | ---: |
| rustc's incremental data | 723.9 | 715.4 |
| Executables (199) | 709.5 | 586.4 |
| Object files | 285.7 | 773.6 |
| `.rlib`, `.rmeta`, `.dylib`, the rest | 177.0 | 196.3 |

[`docs/perf/2026-12-target-size.md`](perf/2026-12-target-size.md) has the breakdown inside each kind, every setting
tried (1,207 MB with flags and tokio as a shared library, 518 MB with incremental compilation off as well), and what
stands between that and 200 MB.

## Profiling the code generator

Most of the code generator's time and memory goes to a few large units, and those can be measured outside a build.
To keep the units of a crate as JSON next to its objects, build with `ZRUST_KEEP_ZRMIR=1`. Then run `zrust-codegen`
on them alone. For tokio's largest test crate:

    ZRUST_KEEP_ZRMIR=1 CARGO_INCREMENTAL=0 RUSTC=$PWD/zig-out/bin/zrust-rustc \
        cargo test -p tokio --features full --test rt_common --no-run      # in a tokio checkout
    units=(target/debug/deps/rt_common-*.zrmir)
    /usr/bin/time -l zig-out/bin/zrust-codegen --threads 1 --in $units --out ${units/%.zrmir/.o}

`/usr/bin/time -l` reports the peak RSS ("maximum resident set size"), and the user plus system time is the CPU time.
macOS `sample <pid> 30 1 -file out.txt` while it runs shows where the time goes. In a build, the shim streams the same
units in their binary form instead (`docs/ZRMIR.md`). JSON is slower to decode, so it gives a larger total than the
build sees, but zjit and LLVM do the same work on it.

Where the time went on `rt_common` (one thread, busy samples). Before these changes: zjit 80%, of which parsing
zjit's text IR (`core.ir.parse`, in zjit) was 41%, writing that text (`Body.lowerBody`) 13%, and zjit's compiler
(`Module.addFunc`) 18%. LLVM, for the units zjit refuses, was 13%, and decoding ZRMIR 5%. Peak RSS went to
per-function garbage that the unit's arena kept, which is fixed by the per-item arena in [`ZJIT.md`](ZJIT.md#memory-and-time-of-a-unit).
Since then a body is no longer written as text and parsed: `zjit/body.zig` builds zjit's IR through its builder
([`ZJIT.md`](ZJIT.md#how-a-body-is-lowered)). On the binary units of `rt_common` at one thread, that took the code
generator from 1.62 s to 0.94 s of CPU time, at the same peak RSS (195 MB), and from 15.97 s to 11.64 s over every
code generator run of the tokio test build. Where the time goes now (busy samples of three runs): zjit 55%, of which
its compiler 28%, the lowering 19% and writing the object 4%; LLVM, for the six units of seventeen that zjit refuses,
34%; decoding and validating ZRMIR 9%. zjit's parser (sped up in pyrlyn/zjit#96) now reads only the two shims of a
crate, so that change no longer matters to a build.

## Profiling the shim

The shim runs inside rustc, so a crate's rustc is what to measure. Take the rustc command of one crate from
`cargo test ... -v` (or keep it with a `RUSTC_WRAPPER`), run it again on its own under `/usr/bin/time -l`, and sample
it with `sample <pid> 60 1 -file out.txt`. `ZRUST_CODEGEN_THREADS=1` keeps the code generator's share of the CPU time
the same from run to run. In the call graph, `zrust_shim::encode::encode_cgu` is the encoding of the units, and the
closure of `codegen_crate` around it is their serializing (`binary::to_vec`) and the writing to the code generator.

For `rt_common`, encoding is about a second of rustc's 4.6 s of CPU time. The tables of a module and the caches of a
crate (`Table`, `CrateCache` in `shim/src/encode.rs`) hash their keys as rustc's own tables do (`FxHashMap`): with the
standard library's SipHash, hashing was 82 to 102 ms of that second (five runs), not least because whole `FnAbi`
values are keys, and it is now 6 to 18 ms. A table's ids are positions and no map is walked, so the stream does not
depend on the hasher: it is byte for byte the same.

Tried and left out: writing every unit into one buffer in place of one buffer per unit. It saved 9 ms of serializing
on `rt_common`, and raised rustc's peak RSS by 3 MB, because the buffer of the largest unit stays while the later ones
are encoded.
