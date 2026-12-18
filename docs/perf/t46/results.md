---
title: "Strict debug through the first correct Vim symbol result"
tags:
  - zrust
  - research
---

# Strict debug through the first correct Vim symbol result

The candidate took **2.60 s median and 2.71 s p95** across 20 ordinary
rust-analyzer body edits. Each round rotated the order of the three modes.
The timer starts before the save and includes the build, a fresh headless
Vim, a new server, version verification and a checked LSP document symbol.
See the [75 raw observations](vim.csv). The median averages the two middle
times. The p95 is observation 19 in each sorted set of 20. The other rows
are individual observations. All values below are seconds.

| Scenario | Stock nightly | Base strict | Native runner |
| --- | ---: | ---: | ---: |
| Cold | 40.55 | 43.24 | 40.85 |
| No change | 3.79 | 3.11 | 0.60 |
| Body p50 | 5.95 | 5.96 | 2.60 |
| Body p95 | 10.31 | 7.74 | 2.71 |
| Public API | 7.03 | 6.96 | 3.67 |
| Toggle feature | 32.95 | 36.74 | 33.56 |
| Restore sources and features | 12.50 | 7.58 | 4.20 |

The largest improvement was from spawning the server through the
initialize response. Its median fell from 2.928 to 0.367 s. Save through
Cargo fell from 2.986 to 2.205 s. Opening the document and checking the
symbol took 0.003 s on the candidate. The client verifies the unique version
from the changed formatter and a different unsaved symbol on every run.
This is a syntax request in a small Cargo project. It does not wait for a
full index or semantic completions. [The earlier auto measurements](../t45/first-result.md)
ended at a command-line version check.

## Opening the real source file

A [second series of 60 observations](workspace.csv) used the same three
workspaces and targets immediately following rollback. This additional
experiment changed the probe as follows. For edits 21 through 40, pass
the edited rust-analyzer root as the LSP root and Vim working directory.
Set CARGO_NET_OFFLINE=true in the editor. Open
`crates/rust-analyzer/src/version.rs` and use its URI in didOpen.
Append the unique unsaved function to the buffer. Require both VersionInfo
and version in the symbol list, then require exactly one match by the
fresh function name and kind. Keep the independent server version check,
order rotation and time boundaries. All checks passed. The first edit
after rollback is included. These rows are separate from the default run.

| Time through the checked response, seconds | Stock nightly | Base strict | Native runner |
| --- | ---: | ---: | ---: |
| Body p50 | 6.20 | 6.27 | 2.93 |
| Body p95 | 7.09 | 9.19 | 3.10 |

The candidate's median save-through-build time was 2.519 s, initialization
took 0.399 s and the document request took 0.006 s. The largest candidate
total was 3.193 s. The machine was shared and these are observed timings
for the pinned checkout and this request.

## Invalidation

Only two rustc compilations ran per candidate body edit. The library reused
253 of 256 CGUs and the binary reused all 132. The unchanged build
launched no compiler with an output request. Adding an ide-ssr public
function and calling it in the formatter touched four units at the crate
level. The server reported the function's result, 73. Both this edit and
rollback reused 720 of 775 regular CGUs. Enabling force-always-assert
changed the version suffix from false to true, invalidating a larger graph.
Thirty compiler calls reused zero of 5,511 regular CGUs and spent 32.984 s
in the build. Reverting returned to the prior feature graph.

The native Cargo entry separates host and target artifacts from previous
LLVM builds by hashing installed tool paths and contents, the target,
backend mode and toolchain pin. Cargo and rustc handle changes to sources,
crate metadata, features, flags and dependency fingerprints. The dedicated
entry point covers standard profiles on Apple Silicon. A manually set
RUSTC on an existing Cargo target does not gain this separation.

## Revisions and machine

Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1 (26A434), Vim 9.1 arm64.
Zig 0.17.1, backend LLVM 22.1.8, ZJIT
`5ba4be44a197bead53db430e8dfe85c347ac515b`.
The stock compiler and the ZRust frontend both use nightly-2026-11-24,
rustc `20fe935d50367c0ff8872c2ebfa050c5c99d9201` (upstream LLVM 23.1.6).

| Input | Git revision |
| --- | --- |
| rust-analyzer | `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` |
| Base ZRust, #91 | `ec31b88fbc0f1752b53ce54f7881a3c32f2f2ab4` |
| Shared libtest, #93 | `b39d5fde96af4b6d2cda63461510b828406d3e95` |
| Strict regression checks, #94 | `5d85a64b47176a12d256c05549b2888be370b1f5` |
| Build script probes, #95 | `bd1ead7b57b246ca99ccdbeab540be95fe23d261` |
| Native Cargo entry, #96 | `2bcd08e0e09d03d57774b106c41898480d32c553` |
| Benchmark, #97 | `184e6a61b22edd9140c151d598a573a2b784914e` |
| Tokio | `0dfdc6ac20029a0c0271626379504318d4f1c7f2` |

The measured compiler was built from a clean archive of #95 with the
diffs of #93, #94 and #96 against the base applied in order. #97 supplied
the harness. The [run instructions](../strict-lsp.md) use a locked offline
build with 16 jobs and incremental compilation. The rust-analyzer lockfile
SHA-256 was `f7f70e4377fa7a3d65d42a3eb57324605778d01443bb45e4dd070d1858ef8a45`.
Cold means empty target directories with dependencies already fetched.
The base uses strict dev codegen and the system linker. The candidate uses
`zrust cargo build`, an explicit native target, dynamic std and the native
runner. This compares complete workflows. The change includes host and
target separation and a correction to Cargo probe handling.

## Where the time goes

[Three separate instrumented body edits](phases.csv) used rustc
`-Ztime-passes` for the library and binary, timestamps around each driver
invocation, stream and worker timers and runner timestamps through
initialization. Instrumentation adds overhead. These rows are excluded
from the benchmark. Timings are medians and include nested or overlapping
work, so they cannot be summed.

| Interval | ms |
| --- | ---: |
| Save, launcher, Cargo, probes and wrapper work outside both driver calls | 387 |
| Union of both rustc driver calls | 2,115 |
| Macro expansion across both crates | 345 |
| Type checking | 35 |
| Monomorphization graph walk | 234 |
| Dependency graph serialization | 139 |
| Crate metadata | 430 |
| rustc codegen_crate including incremental bookkeeping | 226 |
| Streaming ZRMIR and compilation | 40 |
| ZRMIR preparation and encoding excluding pipe writes | 37 |
| Worker decode, summed across three CGUs | 1.19 |
| Worker native compilation, summed across three CGUs | 3.25 |
| rustc run_linker including launcher creation | 64 |
| Runner through LSP initialization | 352 |
| Dynamic libraries | 3.60 |
| In-memory link | 268 |
| Post-link setup through initializers | 0.15 |
| Open and checked response | 2.83 |

The runner already links needed archive members and defers debugger
information until requested. Compiling individual functions on demand
would address little of the measured time and complicate initialization,
unwind, TLS and function identity. The next large costs are in rustc
and the in-memory link.

## Provider checks

Both ZRust installations omitted `libzrust_codegen_llvm.dylib` from the
start. The candidate produced 6,335 native units on 240 live cold compiler
calls, then three per body edit. All five backend LLVM counters (load,
compile, helpers, inspect, version) and object-cache hits were zero throughout.
Live wrapper logs distinguish compilation from Cargo replay. The stock
nightly has no such instrumentation. It uses its own LLVM backend.
The corrected driver answered four metadata probes without codegen.
The base rejected six, which can change build script decisions.

A forced LLVM compile failed to load the omitted library. A C-variadic
fixture failed explicitly with all five counters zero. The regression suite
primes a Cargo graph with LLVM and also exercises the fallback object cache.
Changing RUSTFLAGS changed the output. Replacing the private code generator
with an instrumented build created a second target namespace. Subsequent
unchanged runs reused the new graph. With the complete installation, a
separate Cargo fixture compiled two units in each of release and bench,
all LLVM with zero native units.

The driver, code generator and runner directly link only libSystem. The
rustc shim still links the nightly frontend and its libLLVM 23.1.6.
The runtime dyld trace included Apple's GPUCompiler libllvm-flatbuffers.
Neither the backend provider nor an ORC runner was loaded. System security
settings were unchanged.

## Tokio and debugging

Used the pinned Tokio checkout with lockfile SHA-256
`4293ba00e3ec5983a9fe8b93c332ed383e60013e0acb03dc35a156cb84aad5fc`.
From an unchanged source snapshot with a private native-only installation
and a new target, run the following with the pinned nightly.

```sh
export ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1
export CARGO_INCREMENTAL=1 RUST_TEST_THREADS=1
"$NATIVE/bin/zrust" cargo test --locked --offline -p tokio --features full --lib --tests -j4 --no-run
"$NATIVE/bin/zrust" cargo test --locked --offline -p tokio --features full --lib --tests -j4 --no-run
"$NATIVE/bin/zrust" cargo test --locked --offline -p tokio --features full --lib --tests -j4
```

All 1,607 tests in 190 harnesses passed, zero failures or ignored tests.
The [audit](tokio.csv) counted 272 cold compiler processes, 11,372 native
units and zero LLVM calls. No-op recompiled nothing. Changing
`available_permits` with `.wrapping_add(0)` and then reverting it each
reused 432 of 435 CGUs. All 33 sync_semaphore tests passed both times.

For storage only, a separate copy used dynamic Tokio and std, legacy
mangling and the [shared test runtime](../../SMALL_TARGET.md). A hard-linked
file counts once by device and inode. The strict base used 460,147,542 bytes.
The merge tree of #51 (`e09e65cbd488e3c21f36514baf7370c78c555bdb` on
the base above, tree `db423f4d544e051b44d7123ea5bc622b8253fa8c`) used
375,889,788 bytes. The independent #93 change used 375,887,688 bytes.
All three configurations passed the same 1,607 tests. The **200 MB goal
remains open**. No archive packing or restoration runs on the edit path.

LLDB stopped at sync_semaphore.rs:59, printed a backtrace, stepped to
line 60 and continued through add_permits_open on both shared-runtime builds.
With the native runner, LLDB stopped in VersionInfo::fmt at version.rs:28:9,
printed the stack and continued to exit 0. This LLDB warns that its Rust
language plugin is absent, limiting variable inspection. The debugger run
took 38.66 s and is separate from the editor benchmark.

```sh
xcrun lldb -b -o 'settings set plugin.jit-loader.gdb.enable on' \
  -o 'breakpoint set -f version.rs -l 28 --move-to-nearest-code false' \
  -o run -o bt -o 'image list -b' -o 'breakpoint disable 1' -o continue \
  -- "$NATIVE/bin/zrust-jit" "$LAUNCHER" --version
```
