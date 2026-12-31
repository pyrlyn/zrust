---
title: Build and test
tags:
  - zrust
  - guide
---

# Build and test

[toolchain.md](../toolchain.md) is the maintained list of tools, versions and tasks; this note is the short path
through it.

## Toolchain

`mise install` at the repository root installs what `mise.toml` pins:

| Tool | Version | Notes |
| --- | --- | --- |
| Zig | 0.17.1 | Builds everything but the shim, and runs the build. |
| LLVM (`conda:llvmdev`) | 22.1.8 | Headers, `llvm-config` and `libLLVM-22`. Linux and macOS only. The major version must be the one Zig is built against. |
| Rust | `nightly-2026-11-24` with `rust-src`, `rustc-dev`, `llvm-tools` | Installed through rustup; `rust-toolchain.toml` holds the same pin. |

`python3` comes from the host and needs only its standard library. The one Zig dependency is the zjit package,
pinned by commit in `build.zig.zon`.

Supported hosts for a full build are macOS arm64 and Linux x86_64. A full build on Windows is not supported;
[toolchain.md](../toolchain.md) lists what it would need.

## Build

```sh
mise install       # Zig, LLVM 22 and the pinned nightly
mise run build     # zig build
```

`zig build` installs into `zig-out/`:

- `bin/zrust`, `bin/zrust-rustc`, `bin/zrust-codegen`, `bin/zrust-jit`, `bin/zrust-jit-ld`
- `lib/libzrust_codegen_llvm` and `lib/libzrust_shim` (`.dylib` or `.so`)

On Apple Silicon, build the separate [experimental MIR runner](MIR_RUN.md) with `mise run build-mir` and run its local suite with `mise run test-mir`. For the rust-analyzer checks, [prepare the pinned checkout and Cargo downloads](MIR_RUN.md#cargo-library-mode) and set `RA` to its absolute path.

| Check | Command |
| --- | --- |
| [Direct parser calls](perf/mir-parser.md) | `mise run test-mir-parser -- --source "$RA"` |
| [Native dependencies](perf/mir-native.md) | `mise run test-mir-native -- --source "$RA"` |
| [Adapter reuse after dependency edits](perf/mir-adapter.md) | `mise run test-mir-adapter -- --source "$RA"` |
| [Checked MIR reuse, edits and promotion](perf/mir-cache.md) | `mise run test-mir-cache -- --source "$RA"` |
| [Repeat launches without Cargo or rustc](perf/mir-warm.md) | `mise run test-mir-warm -- --source "$RA"` |
| [Recheck library edits with rustc](perf/mir-recheck.md) | `mise run test-mir-recheck -- --source "$RA"` |
| [Recheck native dependency edits with rustc](perf/mir-deps.md) | `mise run test-mir-deps -- --source "$RA"` |
| [Recheck transitive edits with rustc](perf/mir-transitive.md) | `mise run test-mir-transitive -- --source "$RA"` |
| [Recheck a shared dependency with rustc](perf/mir-shared.md) | `mise run test-mir-shared -- --source "$RA"` |

Options of `build.zig`:

- `-Doptimize=<mode>`: the default is `safe` (optimized, safety checks on). `-Doptimize=debug` builds for a debugger
  and compiles a crate several times slower.
- `-Dllvm-config=<path>`: the `llvm-config` of another LLVM 22 install. The build stops if it reports another major
  version.

`zig build jit` builds only `zrust-jit` and `zrust-jit-ld`.

The shim is built by Cargo (`cargo build --release --locked` in `shim/`) as a step of `zig build`, always for the
host. `zig build` also asks `rustup which` for the pinned nightly's rustc and stores the path in the driver.

## Test

```sh
mise run test            # zig build test: everything below
zig build test-run-pass  # only the programs in tests/run-pass
```

`zig build test` runs:

- the unit tests of the driver, ZRMIR, the frontend cache, prepared Cargo sets, the JIT linker, the incremental
  choice, the exported-symbols rule, the atomic writers, and both halves of the code generator;
- the shim's unit tests (`cargo test --release --locked`);
- a ZRMIR dump of every program in `tests/run-pass/` and of the shim crate itself, with and without `-O`;
- `test-run-pass`: every program is built and run by stock rustc and by ZRust (twice, with and without `-O`), and
  compared with the directives in its header comments;
- zjit refusals, LTO refusals, multi-crate builds, incremental reuse, the object cache, loading LLVM on demand;
- on Apple Silicon also JIT mode, `zrust cargo`, prepared sets, deferred MIR checking of debug libraries, and the
  native ABI checks.

Tests compile with `ZRUST_VERIFY_IR=1`, which has LLVM verify every module it compiles. A module that comes out of the
object cache is not compiled, so it is not verified again.

The header directives of a run-pass program (`runPassPrograms` in `build.zig`): `expect-stdout`, `expect-exit`,
`expect-panic`, `rustc-flags`, `unsupported`, `zjit: strict`. An unknown directive stops the build. The table with
their meaning is in the [README](../README.md), "Tests".

Narrower tasks that need no LLVM: `mise run test-zrmir`, `mise run test-frontend-cache`,
`mise run test-object-cache`. `build.zig` also declares named steps for single groups, such as `test-driver` and
`test-jit-link`.

## Other checks

| Task | What it does |
| --- | --- |
| `mise run smoke` | Prints the versions of the built binaries, runs `tests/support/docs.py`, the tests of the differential tester, and 12 generated programs. |
| `mise run difftest -- --seed 1 --count 20` | Differential tests on generated programs ([DIFFTEST](DIFFTEST.md)). |
| `mise run ui-subset` | The rustc UI tests listed in `tests/ui-subset.txt`; fails below 90% or on a failure that is not listed ([UPSTREAM_TESTS](UPSTREAM_TESTS.md)). |
| `mise run rust-upstream-suite` | Reviewed, pinned rustc UI tests against stock rustc and ZRust. |
| `mise run bench-backend-audit` | Native, mixed and optimized fixtures against the pinned stock rustc. |

`tests/support/docs.py` checks every relative Markdown link, and its `#anchor`, in `README.md`, `toolchain.md` and
all of `docs/`. It also builds `tests/run-pass/hello.rs` and compares the documented command with what it produced,
so it needs a finished build. Notes in this vault link to each other with relative Markdown links so that this check
covers them.

Benchmark tasks (`bench-tokio`, `bench-tokio-incremental`, `bench`, `bench-cargo`, `bench-lsp`, `bench-cold`,
`bench-growth`, `target-size`) are described with their reports: see [Home](Home.md), "Measurements".

## CI

`.github/workflows/ci.yml` runs on pushes to `main` and on pull requests. Tools come from `jdx/mise-action`.
A pull request starts it once, when it is opened, reopened or marked ready for review; drafts and later pushes start
nothing. To run it for the last commit, comment `/ci` or `run ci` on the pull request (`ci-command.yml`). A failed job
stops the rest of the run.

| Job | Runs | Steps |
| --- | --- | --- |
| `build (ubuntu-latest)` | first; the gate | `mise run ci`, then `mise run bench-backend-audit`, then `mise run ui-subset` (Linux only, 15 minute limit) |
| `build (macos-latest)` | after Linux is green | `mise run ci`, then `mise run bench-backend-audit` |
| `build (windows-latest)` | after Linux is green | `mise run ci-windows` |

The Linux job has one more step that runs only for pull request 52 (`mise run rust-upstream-suite`); the workflow
marks it as temporary.

`mise run ci` runs, in order, the script and encoding tests that need no compiler build (`test-zjit-coverage`,
`test-backend-audit`, `test-bench-backend-audit`, `test-rust-upstream-suite`, `test-native-atomic-encoding`,
`test-bench-cargo`, `test-target-size`), then `build`, `test` and `smoke`.

`mise run ci-windows` (`scripts/ci-windows.sh`) checks the Zig and nightly pins and runs `zig test` on
`src/zrmir.zig`, `src/frontend_cache.zig`, `src/incremental.zig`, `src/executable_exports.zig` and
`src/object_cache.zig`.

## SonarCloud

CI-based static analysis runs with the organization-provided `SONAR_TOKEN` on
main pushes and same-repository non-Dependabot pull requests. Automatic Analysis
must be disabled before enabling this workflow. Fork PRs are not given the token.
No coverage report is imported; existing test gates remain independent.
The scanned scope is the Rust shim and Python/shell build tooling; Zig and compiler test fixtures are not analyzed.
