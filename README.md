> [!WARNING]
> **In development.** This project has no stable release yet.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="assets/logo-dark.svg"><img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt=""></picture> ZRust</h1>

ZRust is an experimental Rust compiler backend written in Zig. It reuses a pinned
`rustc` for parsing, analysis, metadata and linking. A thin Rust shim sends
[ZRMIR](docs/ZRMIR.md) to the Zig code generator, which emits native objects
with [ZJIT](docs/ZJIT.md) or uses LLVM, depending on the selected mode.

> Unofficial and independent. ZRust is not affiliated with or endorsed by the
> official Rust project or Rust Foundation. “Rust” is a Rust Foundation
> trademark ([policy](https://rustfoundation.org/policy/rust-trademark-policy/));
> the ZRust name is provisional.

## Installation

[Get the source on GitHub](https://github.com/pyrlyn/zrust). No verified binary release is published yet;
`mise` prepares dependencies for a source build, not a published ZRust package. See [building](#building)
for the setup commands and [installation status](docs/Status.md) for distribution limitations.

| Method | Status |
| --- | --- |
| From source with mise | Supported on macOS arm64 and Linux x86-64. |
| Ready-made archives, Homebrew tap or mise GitHub backend | Not available until a verified binary release and its installer metadata are published. |
| Native Windows build | Not supported. Windows CI covers a subset of toolchain and compiler unit tests, not a Windows compiler executable. |

## Goal

ZRust is measured against two targets for **debug builds**, on projects of every size, from a single crate to a
workspace the size of rust-analyzer:

- **Cold debug builds 10× faster than stock Rust** (the same pinned nightly with its LLVM backend, same sources and
  profile).
- **Incremental rebuilds under 100 ms** after an edit, regardless of how large the project is.

Neither target is reached yet; the numbers below show where ZRust stands. Every change that claims to move toward them
is measured before and after, on a small and a large project, for both the cold build and the incremental rebuild.

## Benchmarks

Time to the first **correct** rust-analyzer document-symbol response on Apple
Silicon, including Cargo and server startup. Values are seconds, **p50 / p95**,
from the linked [strict ZJIT report and raw data](docs/perf/t52/results.md).
“Before” and “after” are the revisions in that report, not unrelated toolchains.

| Scenario | Rounds | Before | After |
| --- | ---: | ---: | ---: |
| Clean build from downloaded sources, quieter series | 10 | 22.81 / 29.17 | **20.14 / 26.49** |
| Empty target, every package except the edited one prepared, as merged | 10 | 4.35 / 5.04 | **3.11 / 3.26** |
| In-place function-body edit | 10 | 2.65 / 8.94 | 2.69 / 4.67 |
| In-place API edit two crates below | 10 | 3.66 / 5.46 | 3.49 / 5.46 |

The prepared row reuses compiled dependencies; it is not a clean build from
sources. A separate run reached a 2.96 s median and 3.36 s p95 with those
dependencies ready, not a general sub-3-second result. The busier from-sources
series improved its median but regressed at p95 (32.67 → 47.18 s). These are
measurements on one host and workload, not general speed guarantees.

For a different workload, the [historical Tokio clean-build report](docs/BENCH_TOKIO.md)
measured 34.2 s for the then-current ZRust vs 28.3 s for its stock pinned nightly,
with all 1,607 tests passing on both. See also the
[T47 stock-vs-strict comparison](docs/perf/t47/results.md) and
[the experimental downstream cutoff](https://github.com/pyrlyn/zrust/pull/117),
which is not part of main.

## Building

Install [mise](https://mise.jdx.dev/). The project pins Zig 0.17.1, LLVM
22.1.8 and Rust `nightly-2026-11-24`; mise installs the Rust components
through rustup. See [toolchain setup](toolchain.md) for host details.

```sh
git clone https://github.com/pyrlyn/zrust.git
cd zrust
mise install
mise run build
zig-out/bin/zrust build tests/run-pass/hello.rs && ./target/hello
```

Keep `zig-out/bin` and `zig-out/lib` together. To use the local installation in
another checkout, add the absolute path to `zig-out/bin` to your shell's
`PATH`, or invoke its `zrust` binary directly. The compiler also needs the
matching Rust nightly on the host. LLVM is loaded on demand for modes that
use it; a strict-native codegen result is not a standalone Rust toolchain.

## Usage

| Mode | What it does |
| --- | --- |
| `ZRUST_BACKEND=auto` (default for standalone builds) | Uses ZJIT for supported unoptimized codegen units, and LLVM for optimized units or a unit ZJIT refuses. |
| `ZRUST_BACKEND=zjit` | Requires native ZJIT; unsupported code or required services fail with a diagnostic rather than using LLVM. |
| `ZRUST_BACKEND=zjit-debug` | Keeps Cargo dev/test on strict ZJIT and release/bench on LLVM. |
| `ZRUST_BACKEND=llvm` | Uses the LLVM backend explicitly. |

Apple Silicon has a dedicated [strict Cargo runner](docs/ZJIT.md#strict-cargo-builds-on-apple-silicon).
From a Cargo project, use the installed `zrust` on `PATH`:

```sh
zrust cargo test
zrust cargo build --release
zrust cargo prepare
```

[Prepared Cargo sets](docs/CARGO_SETS.md) are for supported Apple Silicon
native development builds. Cargo validates the saved inputs before reusing
outputs. Use a fresh target when comparing backend settings. Alternatively,
set `RUSTC` to an absolute path to `zig-out/bin/zrust-rustc` when using Cargo
directly. This is not the same as the Apple Silicon Cargo runner.

The project supports tested `std` programs and Rust/C ABI calls, plus
unwinding, TLS and DWARF line tables where supported. It is not a drop-in
replacement for every rustc target or language construct. LTO is not
supported; use [cross-codegen-unit guidance](docs/CROSS_CGU.md) for available
optimization options. Unsupported ZJIT constructs and ABI cases are tracked
in the [backend reference](docs/ZJIT.md).

## Tests and documentation

```sh
mise run test
mise run smoke
mise run difftest
```

- [Documentation index](docs/Home.md), [toolchain and CI](toolchain.md), and
  [ZRMIR and environment variables](docs/ZRMIR.md)
- [Benchmark methodology](docs/perf/cold-start.md) and
  [target-directory size trade-offs](docs/SMALL_TARGET.md)
- [Project plan](docs/PLAN.md), [roadmap](roadmap.md), and
  [implementation tasks](plan/README.md)

## Related projects

- [Rustx](https://github.com/pyrlyn/rustx) adds syntax sugar through Rust procedural macros.
- [Cargo Slim](https://github.com/pyrlyn/cargo-slim) measures and reduces Cargo build artifacts.

License: GNU General Public License v3.0 or later (GPL-3.0-or-later). See [LICENSE](LICENSE).
Existing terms and attribution notices for previously and separately licensed
material are retained in [LICENSE-APACHE](LICENSE-APACHE) and [NOTICE](NOTICE).
