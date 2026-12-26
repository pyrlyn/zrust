# Toolchain

## Programs

| Program | How to install | Why here | Source |
| --- | --- | --- | --- |
| zig 0.17.1 | mise (`mise.toml`) | Builds the driver and the backend; runs the build | https://github.com/ziglang/zig |
| LLVM 22.1.8 (`llvm-config`, headers, `libLLVM-22`) | mise (`conda:llvmdev` in `mise.toml`), Linux and macOS only | Code generation in `zrust-codegen` (linked by `libzrust_codegen_llvm`, the library it loads when a build needs LLVM); the same major version Zig 0.17.1 is built against | https://github.com/llvm/llvm-project |
| rustc, cargo `nightly-2026-11-24` with `rust-src`, `rustc-dev`, `llvm-tools` | mise (`rust` in `mise.toml`; the same pin is in `rust-toolchain.toml`) | Frontend and middle end that load the shim; builds the shim against `rustc_private` crates. A dated nightly with `rustc-dev` is only distributed through rustup, which mise's rust backend uses | https://github.com/rust-lang/rust |
| rustup | installed by mise's rust backend when missing | `zig build` asks it for the pinned nightly's rustc (`rustup which`), which the `zrust` driver starts by path | https://github.com/rust-lang/rustup |
| codesign | macOS system tool | The MIR test signs only a temporary copy with hardened runtime to provoke executable memory refusal | https://developer.apple.com/documentation/security/code-signing-services |
| Vim 9.1 with +channel and +job | system Vim on Apple Silicon | The optional LSP benchmark opens a real editor buffer | https://github.com/vim/vim |
| python3 | host `PATH` (the benchmarks and smoke checks need only the standard library) | `mise run bench-tokio`, `bench-tokio-incremental`, `single-harness`, `zjit-coverage`, `target-size`, `difftest` and `tests/support/docs.py` | https://github.com/python/cpython |

## mise

`mise install` at the repository root installs the tools in `mise.toml`. `mise run <task>` and `mise exec -- <command>` put those tools on `PATH`. `conda:llvmdev` is limited to `os = ["linux", "macos"]`: conda-forge's Windows package has no `llvm-config` and no `libLLVM-22` shared library, and `build.zig` links that dylib through `llvm-config`.

| Package | Where | Source | Why here |
| --- | --- | --- | --- |
| `zig` | local | https://github.com/ziglang/zig | Compiler and build system |
| `conda:llvmdev` | local (Linux, macOS) | https://github.com/conda-forge/llvmdev-feedstock | LLVM 22 headers, `llvm-config` and shared library |
| `rust` | local | https://github.com/rust-lang/rust | Pinned nightly, including `rustc-dev`, via rustup |

| Task | What it runs |
| --- | --- |
| `mise run build` | `zig build` |
| `mise run test` | `zig build test` |
| `mise run smoke` | version checks of `zrust` and `zrust-codegen`, a listing of `zig-out/lib`, documentation checks, and the differential tests of seed 1 (`scripts/test_difftest.py`, then 12 generated programs) |
| `mise run ci` | the checks of the scripts, then `build`, then `test`, then `smoke` (Linux and macOS CI) |
| `mise run ci-windows` | `bash scripts/ci-windows.sh`: checks the Zig and rustc pins, then the unit tests that do not need LLVM |
| `mise run build-mir` | Build the [experimental Apple Silicon MIR runner](docs/MIR_RUN.md) and shim |
| `mise run run-mir -- FILE.rs` | Run the installed experimental runner |
| `mise run test-mir` | Check the runner, local promotion, native dependencies and refusal paths against the pinned rustc |
| `mise run test-mir-parser -- --source PATH` | Compare the [rust-analyzer parser](docs/perf/mir-parser.md) in stock, interpreted and tiered modes |
| `mise run bench-mir-parser -- --source PATH --out DIR` | Measure the parser with cold and prepared dependencies |
| `mise run test-mir-native -- --source PATH` | Check two [native dependency contracts](docs/perf/mir-native.md) over every Unicode scalar |
| `mise run bench-mir-native -- --source PATH --out DIR` | Measure dependency preparation, binding, first result and the full sweep |
| `mise run test-mir-adapter -- --source PATH` | Compare uncached and cached adapters before and after a parser edit |
| `mise run bench-mir-adapter -- --source PATH --out DIR` | Measure [adapter reuse and invalidation](docs/perf/mir-adapter.md) |
| `mise run test-mir-cache -- --source PATH` | Verify MIR reuse, edits and local promotion on rust-analyzer |
| `mise run bench-mir-cache -- --source PATH --out DIR` | Measure [checked MIR reuse](docs/perf/mir-cache.md) with stock and fresh analysis baselines |
| `mise run test-mir-warm -- --source PATH` | Verify repeat launches without Cargo or rustc and invalidation on rust-analyzer |
| `mise run bench-mir-warm -- --source PATH --out DIR` | Measure [repeat launches](docs/perf/mir-warm.md) against stock Rust and checked MIR with Cargo |
| `mise run test-mir-recheck -- --source PATH` | Check direct rustc runs, dependency invalidation and repeats after rust-analyzer edits |
| `mise run bench-mir-recheck -- --source PATH --out DIR` | Measure [library edits](docs/perf/mir-recheck.md) against stock Rust and warm MIR |
| `mise run test-mir-deps -- --source PATH` | Check direct parser rebuilds and caller and adapter invalidation on rust-analyzer |
| `mise run bench-mir-deps -- --source PATH --out DIR` | Measure [dependency edits](docs/perf/mir-deps.md) against stock Rust and checked restarts through Cargo |
| `mise run test-mir-transitive -- --source PATH` | Check a transitive stdx edit through the native parser on rust-analyzer |
| `mise run bench-mir-transitive -- --source PATH --out DIR` | Measure [transitive edits](docs/perf/mir-transitive.md) against stock Rust and direct-dependency rechecks |
| `mise run test-mir-shared -- --source PATH` | Check a shared stdx edit through two consumers in a temporary rust-analyzer workspace |
| `mise run bench-mir-shared -- --source PATH --out DIR` | Measure [shared edits](docs/perf/mir-shared.md) against stock Rust and the single-consumer mode |
| `mise run check-mir-backend` | Existing strict selection, Cargo JIT and linker tests |
| `mise run bench-mir -- --out DIR` | Measure checked single-file launches after both builds |
| `mise run test-zrmir` | `zig test src/zrmir.zig` |
| `mise run test-frontend-cache` | `zig test src/frontend_cache.zig` |
| `mise run test-object-cache` | `zig test src/object_cache.zig` |
| `mise run bench-tokio` | `python3 scripts/bench_tokio.py` |
| `mise run bench-tokio-incremental` | `python3 scripts/bench_tokio_incremental.py` |
| `mise run single-harness` | `python3 scripts/single_harness.py` |
| `mise run difftest` | `python3 scripts/difftest.py` |
| `mise run zjit-coverage` | `python3 scripts/zjit_coverage.py` |
| `mise run target-size` | `python3 scripts/target_size.py` |

## GitHub Actions

The CI workflow is `.github/workflows/ci.yml`. After checkout, the first tool step is `jdx/mise-action`, which runs `mise install`. Every later step is `mise run`. There is no SonarCloud job. Releases have a workflow of their own, `.github/workflows/release.yml`.

| Package | Where | Source | Why here |
| --- | --- | --- | --- |
| `actions/checkout` | local | https://github.com/actions/checkout | Check out the repository in CI (not a toolchain install; mise cannot replace it) |
| `jdx/mise-action` | local | https://github.com/jdx/mise-action | Install mise itself and the `mise.toml` tools. mise cannot install the action that bootstraps it |
| `pyrlyn/ci` | local | https://github.com/pyrlyn/ci | Start CI from a `/ci` comment on a pull request, stop the run when a job fails, copy the result of a manual run to its commit |

Jobs, all without `continue-on-error`:

| Job name | Runner | When it runs | Commands |
| --- | --- | --- | --- |
| `build (ubuntu-latest)` | `ubuntu-latest` | first, the gate | `mise run ci` (the checks of the scripts, build, test, smoke in order), then the native provider fixtures and rustc's UI subset |
| `build (macos-latest)` | `macos-latest` | after Linux is green, in parallel with Windows | `mise run ci` and the native provider fixtures as on Linux, and the stock compiler cross-CGU oracle |
| `build (windows-latest)` | `windows-latest` | after Linux is green, in parallel with macOS | `mise run ci-windows` |

### What a full Windows build would need

`zig build` is not run on Windows. These are the blockers, not skipped checks:

- `build.zig` calls `llvm-config` and links `libLLVM-22`. conda-forge `llvmdev` on Windows ships neither `llvm-config` nor that dylib (LLVM does not build `LLVM_BUILD_LLVM_DYLIB` there). A port would have to drive LLVM from CMake metadata and link a different library, then locate the DLL at run time without rpath. `zrust-codegen` loads its LLVM half with the C library's `dlopen` (`src/codegen/llvm_library.zig` refuses to compile without libc), so a port also needs that half as a DLL and a loader for it.
- Several tests invoke POSIX shell (`tests/support/codegen-args.sh`, and `build.zig` steps that call `grep` or `/bin/sh` to run `llvm-readobj`).
- Unwinding on MSVC is refused: the code generator has no landing pads on that target.
- Zig 0.17.1's standard library panics on `dirSetTimestamps` on Windows, so the object cache does not update the last-use time of an entry on that OS (a miss only makes the entry look older), and the LRU-trimming and hard-link unit tests are skipped there (Zig 0.17.1 has no `dirSetTimestamps` or `dirHardLink` on Windows).

The Windows job therefore runs an honest subset: it installs Zig and the pinned nightly through mise, checks those pins, and runs the ZRMIR, frontend-cache and object-cache unit tests, which do not link LLVM.

## Rust sysroot (`rustc-dev` component)

The shim has no `[dependencies]`: every crate it uses ships with the pinned nightly and is named with `extern crate`.

| Package | Where | Source | Why here |
| --- | --- | --- | --- |
| `rustc_driver`, `rustc_codegen_ssa`, `rustc_incremental`, `rustc_fs_util`, `rustc_middle`, `rustc_session`, `rustc_target`, `rustc_metadata`, `rustc_span`, `rustc_attr_ir`, `smallvec` | global | https://github.com/rust-lang/rust/tree/master/compiler | The `CodegenBackend` interface and the queries behind it |
| `rustc_public`, `rustc_public_bridge` | global | https://github.com/rust-lang/rust/tree/master/compiler/rustc_public | Reading monomorphic MIR, types, layouts and ABIs |
| `serde`, `serde_json` | global | https://github.com/serde-rs/serde, https://github.com/serde-rs/json | Writing ZRMIR as JSON; the copies `rustc_public` is built with |
