---
title: ZRust documentation
aliases:
  - Home
tags:
  - zrust
  - moc
---

# ZRust documentation

The map of this vault. The repository root is the vault; notes live in `docs/` and link to each other with relative
Markdown links.

## Start here

- [Installation and release status](Status.md): available source path and distribution limitations.
- [Overview](Overview.md): what ZRust is, what works today and what is planned.
- [Architecture](Architecture.md): the driver, the shim, ZRMIR and the two code generators.
- [Modules](Modules.md): every build target and source area, with paths.
- [Build and test](Build.md): toolchain, `zig build`, the test suite, CI.
- [Usage](Usage.md): the `zrust` commands, Cargo, environment variables.

## Specifications and reference

- [ZRMIR](ZRMIR.md): the format between the shim and `zrust-codegen`.
- [zjit: the code generator of unoptimized builds](ZJIT.md): what it compiles, what it refuses, strict Cargo
  builds, JIT mode.
- [Optimization across codegen units and crates](CROSS_CGU.md): what `-O` does and does not do without LTO.
- [ZRust frontend cache (design)](FRONTEND_CACHE.md): design; step 1 is built.

## Guides

- [Release workflow and binary installation](release.md)
- [Run checked MIR and promote a hot leaf](MIR_RUN.md)
- [Prepared Cargo sets](CARGO_SETS.md): `zrust cargo prepare`.
- [Workspace path remapping and the crate cache](WORKSPACE_CACHE.md): a second checkout of the same sources.
- [A smaller target directory](SMALL_TARGET.md): Cargo and rustc settings and what each saves.
- [Differential tests on generated programs](DIFFTEST.md): `mise run difftest`.
- [Pinned upstream Rust compiler tests](UPSTREAM_TESTS.md): rustc's own tests run through ZRust.
- [Running the ZRust tokio benchmark with zbmk](benchmarks/ZBMK.md).

## Plan and history

- [Remaining work](remaining-work.md): what is still open, by priority, with links to its source.
- [Project plan](PLAN.md): the two tracks, what to study, phases of Track B.
- [Agent prompt for Track A](AGENT_PROMPT.md): the original implementation instructions and phases A0 to A8.
  [plan/README.md](../plan/README.md) records where the implementation departed from it.

Root files, plain Markdown outside the vault's conventions:

- [README.md](../README.md): status, building, usage, tests.
- [toolchain.md](../toolchain.md): tools, versions, `mise` tasks, CI jobs.
- [roadmap.md](../roadmap.md): approved future work.
- [ideas.md](../ideas.md): ideas that are not approved.
- [plan/README.md](../plan/README.md): design decisions and the task list; one folder per task in `plan/`.
- [AGENTS.md](../AGENTS.md): rules for contributors.

## Measurements

- [ZRust on tokio: clean-build benchmark](BENCH_TOKIO.md): the main comparison against stock rustc, with its
  history.

Reports in `docs/perf/`, each with the data it was taken from beside it:

- [Time to checked exit with the MIR runner](perf/mir-run.md)
- [Run the rust-analyzer whitespace predicate with Cargo, MIR and ZJIT](perf/mir-parser.md)
- [Call native rust-analyzer dependencies from MIR](perf/mir-native.md)
- [Reuse a checked native adapter across MIR launches](perf/mir-adapter.md)
- [Reuse checked MIR without repeating root analysis](perf/mir-cache.md)
- [Repeat a checked MIR launch without Cargo or rustc](perf/mir-warm.md)
- [Recheck a library edit with rustc, skipping Cargo](perf/mir-recheck.md)
- [Rebuild a native dependency and recheck its caller without Cargo](perf/mir-deps.md)
- [Recheck a transitive edit through the native parser](perf/mir-transitive.md)
- [Recheck a shared dependency and its consumers](perf/mir-shared.md)
- [Executables without exported symbols](perf/2026-12-executable-exports.md)
- [Which crates are compiled incrementally](perf/2026-12-incremental-choice.md)
- [Rebuilds after an edit: units reused under `-C incremental`](perf/2026-12-incremental-rebuilds.md)
- [Compile speed and memory after #29 and #30: where the time goes](perf/2026-12-research.md)
- [The settings for a small target directory](perf/2026-12-small-target.md)
- [Object files of a crate's earlier compilations](perf/2026-12-stale-objects.md)
- [T24 on Apple Silicon, 2026-12-15](perf/2026-12-t24-live.md)
- [T24: lossless storage experiments (2026-12-03)](perf/2026-12-t24-storage.md)
- [T25: cold provider baseline on Dec 3, 2026](perf/2026-12-t25-native-baseline.md)
- [T26: generated-program differential tests, first runs](perf/2026-12-t26-difftest.md)
- [T27: what stays on LLVM, and `bitreverse` on zjit](perf/2026-12-t27-bitreverse.md)
- [T28: optimization across codegen units and crates, measured](perf/2026-12-t28-cross-cgu.md)
- [T29: scalar locals in registers (unoptimized builds)](perf/2026-12-t29-register-locals.md)
- [T30: branches on comparisons, checked arithmetic in registers (unoptimized builds)](perf/2026-12-t30-fused-branches.md)
- [T31: intrinsics with a body of their own, built in place (unoptimized builds)](perf/2026-12-t31-native-intrinsics.md)
- [T32: `#[inline(always)]` callees lowered in place (unoptimized builds)](perf/2026-12-t32-inline-always.md)
- [SIMD intrinsics from scalar operations: no unit of a tokio test build left for LLVM](perf/2026-12-t33-simd-lanes.md)
- [T35. Float SIMD and integer reductions, compiled by zjit](perf/2026-12-t35-simd-float.md)
- [Tokio test build after T33 landed on main](perf/2026-12-t35-tokio-recheck.md)
- [What zjit refuses in strict debug builds of Tokio and rust-analyzer (T43)](perf/2026-12-t43-refusals.md)
- [T49: serde, regex and ripgrep through zjit alone](perf/2026-12-t49-strict-crates.md)
- [Target directory size: where the bytes of a tokio test build go, and what brings it to 200 MB](perf/2026-12-target-size.md)
- [T37. Cargo baseline on Apple Silicon, 2026-12-13](perf/cargo.md)
- [Cold starts through a checked editor response](perf/cold-start.md)
- [How builds grow with the number of crates](perf/growth.md)
- [From a Rust edit to a Vim symbol result](perf/strict-lsp.md)
- [T38. Stream incremental identity inputs](perf/t38/README.md)
- [T39. Auto cache provider startup](perf/t39/README.md)
- [T40.1: remembered cache salts](perf/t40/README.md)
- [rust-analyzer: ZRust, nightly, Forge and stable](perf/t40/rust-analyzer.md)
- [T40.4: units without visible paths](perf/t40/visible-paths.md)
- [T40: the wait for zrust-codegen, and a second checkout](perf/t40/wait-and-second-checkout.md)
- [T45: a repeated rust-analyzer edit through the first version check](perf/t45/first-result.md)
- [T45: the native runner's in-memory link](perf/t45/runner-link.md)
- [Strict debug through the first correct Vim symbol result](perf/t46/results.md)
- [T47: cold starts of rust-analyzer](perf/t47/results.md)
- [T52: less work before the first answer](perf/t52/results.md)
- [Live target size for native Tokio tests](perf/t54/results.md)
- [T72: starting a JIT program from its stored image](perf/t72/results.md)
- [T55: what makes a cold start grow with the project](perf/t55/analysis.md)
- [T55: how long a start takes as the project grows](perf/t55/results.md)
- [T57. Strict builds through an unsaved rust-analyzer answer](perf/t57/results.md)
- [T73. Forge v0.2.4 on Linux x86-64 versus ZRust](perf/t73/results.md)
- [T74. Cold start of rust-analyzer: Forge v0.2.4 versus ZRust](perf/t74/results.md)
- [T75: codegen inside zrust-codegen versus Forge](perf/t75/results.md)
- [Cold debug rust-analyzer: deferred MIR checking and incremental auto](perf/cold-frontend/results.md)
