---
title: Overview
tags:
  - zrust
  - overview
---

# Overview

ZRust is an experimental Rust compiler. Its own code is written in Zig, and it generates machine code through LLVM
and, for unoptimized builds, through [zjit](ZJIT.md). It is an unofficial project, not affiliated with the Rust
project or the Rust Foundation; the notice in the [README](../README.md) says so in full.

## How it compiles Rust

ZRust does not parse or type-check Rust itself. It follows "Track A" of the [project plan](PLAN.md): the pinned
nightly `rustc` does everything up to monomorphized MIR, and ZRust replaces the code generator.

- `zrust`, the driver, starts the pinned `rustc` with `-Zcodegen-backend` pointing at the shim.
- The shim (`shim/`, the only Rust code in the repository) implements rustc's `CodegenBackend`. It writes every
  codegen unit out as [ZRMIR](ZRMIR.md) and hands it to `zrust-codegen`.
- `zrust-codegen` (Zig) turns each unit into an object file, with zjit or with LLVM 22.
- rustc links the objects as it would link its own.

[Architecture](Architecture.md) describes the parts and the data that moves between them.

## Who it is for

People who work on the compiler itself, and people who want to measure it: the repository carries benchmarks against
stock rustc on tokio, rust-analyzer and generated workspaces (see [Home](Home.md), "Measurements"). The version in
`build.zig.zon` is `0.0.0`, and there is no release workflow ([toolchain.md](../toolchain.md)).

## What works today

The status paragraph of the [README](../README.md) is the maintained statement of what compiles; in short:

- Programs that use `std` build and run, including unwinding panics, `catch_unwind` and `-C panic=abort`.
- `-g` and `-C debuginfo` give DWARF line tables. Variables and types are not described yet
  (`src/codegen/debuginfo.zig`).
- Unoptimized codegen units go to zjit where zjit can compile them and to LLVM otherwise; optimized builds use
  LLVM ([ZJIT](ZJIT.md), "Which code generator runs").
- Incremental compilation reuses rustc's work products, and `ZRUST_OBJECT_CACHE` keeps a content-addressed cache
  of object files ([ZRMIR](ZRMIR.md), §8.1).
- Cargo works through `RUSTC=zig-out/bin/zrust-rustc`. `zrust cargo` and JIT mode exist on Apple Silicon only
  ([Usage](Usage.md)).
- A construct the code generator does not implement is refused with an error that names it; nothing is approximated
  (decision "Refuse, never approximate" in [plan/README.md](../plan/README.md)).

Not supported, as the code and the docs state it:

- LTO. `-C lto=thin` and `-C lto=fat` are refused for a crate that links ([CROSS_CGU](CROSS_CGU.md)).
- Unwinding on targets without landing pads (MSVC, wasm).
- A full build on Windows. CI there runs only the unit tests that do not need LLVM
  ([toolchain.md](../toolchain.md)).

## What is planned

- Approved future work is in [roadmap.md](../roadmap.md); tasks are in [plan/](../plan/README.md).
- The frontend cache is a design with its first step built (`src/frontend_cache.zig`): see
  [FRONTEND_CACHE](FRONTEND_CACHE.md).
- "Track B", a frontend written in Zig, is described in the [plan](PLAN.md) and listed in
  [ideas.md](../ideas.md) as not approved.

## Related pyrlyn projects

- [pyrlyn/zjit](https://github.com/pyrlyn/zjit) is a build dependency: a Zig package pinned by commit in
  `build.zig.zon`. It compiles the unoptimized units and provides the executable memory of JIT mode. None of its
  code is copied into this repository.
- zbmk and pyrlyn-charts are optional tools for the benchmark tasks; `scripts/zbmk_bench.py` pins and fetches them
  ([ZBMK](benchmarks/ZBMK.md)).
