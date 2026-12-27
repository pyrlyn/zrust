---
title: Usage
tags:
  - zrust
  - guide
---

# Usage

ZRust is used from a build of this repository ([Build](Build.md)); there is no packaged install. The commands below
are run from the repository root after `mise run build`.

## The driver: `zrust`

From the usage text in `src/main.zig`:

```text
zrust rustc <rustc arguments>
zrust build <file.rs> [-O] [-o <output>] [rustc arguments]
zrust dump-zrmir <file.rs> [rustc arguments]
zrust cargo <build|run|test|bench> [Cargo arguments]      (Apple Silicon)
zrust cargo prepare [--external] [cargo build arguments]
zrust --version
```

| Command | What it does |
| --- | --- |
| `rustc` | Runs the pinned rustc with ZRust as its code generator. Every rustc argument passes through. |
| `build` | The same, writing into `target/` unless `-o` or `--out-dir` names another place. |
| `dump-zrmir` | Writes the ZRMIR of every codegen unit to `target/zrmir/<file stem>/` instead of compiling, and prints the paths. |
| `cargo` | Runs Cargo with ZRust as its compiler; see below. |

```sh
zig-out/bin/zrust build tests/run-pass/hello.rs && ./target/hello   # hello
zig-out/bin/zrust build tests/run-pass/exit42.rs -C panic=abort -C default-linker-libraries -o a.out
./a.out; echo $?                                                    # 42
zig-out/bin/zrust dump-zrmir tests/run-pass/hello.rs
```

`zig-out/bin/zrust-rustc` is the same program as `zrust rustc`, for tools that take the path of a compiler.

## Cargo

On any supported host, point Cargo at the driver:

```sh
RUSTC=$PWD/zig-out/bin/zrust-rustc cargo build
```

On Apple Silicon, `zrust cargo` sets this up itself (`src/cargo.zig`):

```sh
zig-out/bin/zrust cargo run               # dev build: zjit alone, started by the native runner
zig-out/bin/zrust cargo build --release   # optimized build with LLVM
zig-out/bin/zrust cargo prepare           # keep the dependency units for empty target directories
```

- `--release` (or `-r`) and `cargo bench` build with LLVM (`ZRUST_BACKEND=llvm`).
- Any other `build`, `run` or `test` sets `ZRUST_BACKEND=zjit-debug`: a unit zjit cannot compile stops the build
  instead of going to LLVM. Such a build chooses its own target directory and `--target`, and refuses
  `--target-dir`, `--target` and `--build-dir`; set `CARGO_TARGET_DIR` for the parent directory.
- `zrust cargo` refuses `--profile`: it takes Cargo's standard profiles only. When `ZRUST_BACKEND=zjit-debug` is set
  by hand with `RUSTC=zrust-rustc`, a custom profile is mapped with `ZRUST_CARGO_PROFILE`, for example `quick=dev`
  or `ship=release`.
- `zrust cargo prepare` and `ZRUST_CARGO_SETS` are described in [CARGO_SETS](CARGO_SETS.md).
- Strict Cargo builds are described in [ZJIT](ZJIT.md), "Strict Cargo builds on Apple Silicon"; the test flags
  `--zrust-compact-tests` and `--zrust-test-dylib=<path>` in [SMALL_TARGET](SMALL_TARGET.md).

## Choosing the code generator

`ZRUST_BACKEND` applies to every unit of a compilation ([ZJIT](ZJIT.md), "Which code generator runs"):

| Value | Effect |
| --- | --- |
| `auto` (default) | zjit for an unoptimized object; LLVM for anything optimized and for a unit zjit refuses. |
| `llvm` | LLVM for every unit. |
| `zjit` | zjit for every unit; a refusal, or an optimized unit, is an error. |
| `zjit-debug` | Strict zjit for dev and test units, LLVM for release and bench. |

```sh
ZRUST_BACKEND=llvm zig-out/bin/zrust build tests/run-pass/hello.rs
ZRUST_ZJIT_VERBOSE=1 zig-out/bin/zrust build tests/run-pass/hello.rs   # which code generator took each unit
```

`ZRUST_ZJIT_VERBOSE=2` also lists every refusal; `mise run zjit-coverage < build.log` sums such a log up.

## Environment

The variables a user sets. [ZRMIR](ZRMIR.md), §8 and §9, lists all of them, including the ones the driver and the
shim set for each other.

| Variable | Effect |
| --- | --- |
| `ZRUST_BACKEND` | The code generator, as above. |
| `ZRUST_RUSTC=<path>` | The rustc to run instead of the one found at build time. It must be the pinned nightly's. |
| `ZRUST_INCREMENTAL` | Which crates `-C incremental` holds for: `auto` (default, those large enough to gain from it), `always`, `never`. Unset, `zrust cargo` sets `auto`; `prepare` and a build that installs a prepared set set `always`. |
| `ZRUST_OBJECT_CACHE=<dir>` | Keep object files in `<dir>`, keyed by the module's bytes, and reuse them. Off when unset. |
| `ZRUST_OBJECT_CACHE_MAX_MB=<n>` | Trim the object cache past `n` MiB (default 10240). |
| `ZRUST_RELOCATE_WORKSPACE` | Remap the Cargo workspace root to `.` so another checkout hits the caches. On when a cache is set; `1` forces it, `0`/`off` leaves real paths. Cargo only. |
| `ZRUST_CRATE_CACHE=<dir>` | Keep rustc outputs in `<dir>`, keyed by all their inputs, and restore them in another checkout ([Workspace cache](WORKSPACE_CACHE.md)). Off when unset. |
| `ZRUST_FRONTEND_JOBS=<n>` | `--jobs-frontend` for every rustc the driver starts. Unset: Apple Silicon `zrust cargo` only (min(8, CPUs) for a crate it has not compiled before, 1 for one it has). |
| `ZRUST_MIR_CHECK_AFTER_METADATA` | `0`/`off`/`false`: borrow-check every body of a strict-debug rlib before its metadata. Unset: after the metadata, at `codegen_crate`. |
| `ZRUST_CACHE_VERBOSE=1` | Report how many units came from rustc's incremental cache and from the object cache. Any other value is a file the reports are appended to instead. |
| `ZRUST_CODEGEN_THREADS=<n>` | Threads for the code generator, instead of what rustc's jobserver has free. |
| `ZRUST_VERIFY_IR=1` or `each` | Have LLVM verify the IR of every module, or verify after every pass too. |
| `ZRUST_KEEP_ZRMIR=1` | Keep the ZRMIR files of a build. |
| `ZRUST_ZJIT_VERBOSE=1` or `2` | Report which code generator took each unit, and with `2` every refusal. |
| `ZRUST_BACKEND_AUDIT=1` | Report native, cache and LLVM work for each `zrust-codegen` process. |
| `ZRUST_CODEGEN_TIMES=1` | Print decode, lower, isel, object-write and LLVM milliseconds for each `zrust-codegen` process. Any other non-empty value is a file the line is appended to. |
| `ZRUST_CARGO_SETS=<dir>` | Where `zrust cargo prepare` keeps its sets and where a build looks for one. |
| `ZRUST_CARGO_PROFILE` | Maps a custom Cargo profile to `dev` or `release`. |

## The code generator on its own: `zrust-codegen`

The shim starts it in a build; it also runs by hand on ZRMIR files (usage text in `src/codegen_main.zig`):

```sh
zig-out/bin/zrust-codegen --check --in <file.zrmir>...            # decode and validate
zig-out/bin/zrust-codegen --in <file.zrmir>... --out <file>... [--emit=obj|llvm-ir] [--threads <n>]
zig-out/bin/zrust-codegen --version
```

There is one `--out` file for each `--in` module, in the same order. The target, the CPU and the optimization level
are the ones each module names.

## JIT mode

On Apple Silicon a program can be started from its object files without a link step: rustc is given `zrust-jit-ld`
as its linker, which writes a launcher that runs `zrust-jit`. It is opt-in; the flags and the limits are in
[ZJIT](ZJIT.md#jit-mode-opt-in).

## Limits to know

- No LTO: `-C lto=thin` and `-C lto=fat` are refused for a crate that links. `-C codegen-units=1` optimizes a crate
  as one module ([CROSS_CGU](CROSS_CGU.md)).
- On macOS an executable is linked without exported symbols unless rustc's `-Zexport-executable-symbols` is given
  ([report](perf/2026-12-executable-exports.md)).
- Settings that make a `target` directory smaller are in [SMALL_TARGET](SMALL_TARGET.md).
