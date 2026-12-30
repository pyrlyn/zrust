---
title: "Optimization across codegen units and crates"
tags:
  - zrust
  - reference
---

# Optimization across codegen units and crates

What crosses the boundary of a codegen unit (CGU) and of a crate in a zrust build, what stock rustc adds there with
LTO, and what zrust does with it. Part of pyrlyn/zrust#53; the measurements are in
[`perf/2026-12-t28-cross-cgu.md`](perf/2026-12-t28-cross-cgu.md). The reference design is Forge's crate-wide
optimization through local ThinLTO hooks and whole-program LTO
([architecture](https://github.com/0xtlt/forge/blob/73734054e58bfc0325865247853fb67aa45cbd62/docs/architecture.md)).

## How a crate becomes objects

| Stage | Who | What it decides |
| --- | --- | --- |
| Partitioning | rustc (`collect_and_partition_mono_items`) | Which items go to which CGU, and each item's linkage and visibility. zrust changes nothing here: `-C codegen-units` and the default of 16 for optimized builds (256 under incremental) are rustc's. |
| Lowering | the shim (`shim/src/backend.rs`, `encode.rs`) | One ZRMIR module per CGU, plus the allocator module rustc asks for. Each module carries its items' linkage (`external`, `internal`, `link_once_*`, `weak_*`, `available_externally`, `external_weak`) and visibility as rustc gave them. |
| Code generation | `zrust-codegen` | Every module on its own, in parallel: zjit for an unoptimized one it accepts, LLVM for the rest. LLVM runs `default<O0>` ... `default<O3>`/`Os`/`Oz` on that module alone (`src/codegen/emit.zig`). zjit runs no optimizer. |
| Objects | the shim | One object per CGU, named as rustc names it; one more for the atomic helpers of a crate that needs them (`--helpers`). Under `-C incremental` each regular CGU's object is a work product rustc keeps and reuses while the CGU is unchanged and the same zrust made it (`backend_identity`). `ZRUST_OBJECT_CACHE` keys objects by the module's bytes. Objects of earlier compilations are removed after the link (`stale_objects.rs`). |
| Link | rustc's `link_binary` | The crate's objects, the upstream crates' rlibs (their objects), the system linker. |

Linkage maps one to one: LLVM sets the same linkage and visibility (`src/codegen/module.zig`, `define`); zjit binds
`external` as global, `internal` as local, `link_once_*`/`weak_*` as weak (the linker keeps one copy), leaves an
`available_externally` copy out, hides `hidden` symbols, and refuses `external_weak` and `protected`
(`src/codegen/zjit.zig`, `bindingOf`). Since every CGU and every crate is compiled with the linkage rustc chose,
mixing zjit and LLVM objects, or crates built by zrust and by stock rustc's partitioning, links as stock rustc's
objects do (`tests/multi-crate`).

## Where code crosses a boundary today

Before partitioning, rustc already does most of what an optimizer across units would:

- **MIR inlining** (`-O`, MIR opt level 2) runs on the whole crate before it is split: a small callee in another
  module, which may end up in another CGU, is inlined into its caller in MIR. zrust compiles that MIR.
- **Cross-crate inlinable items** (`#[inline]`, and at `-O` small leaf functions rustc marks inlinable on its own)
  are instantiated in every CGU that uses them, from the upstream crate's MIR, so LLVM sees their bodies.
- **Generics** are instantiated in the crate and CGU that use them (or shared from upstream with `-Z share-generics`
  in debug builds).

What stock rustc adds after partitioning, and zrust does not:

| Stock rustc | When | zrust |
| --- | --- | --- |
| Crate-local ThinLTO: summaries of every CGU, imports of function bodies into the CGUs that call them, then per-CGU optimization | optimized builds with more than one CGU, `-C lto` unset or `off` | Not run. Each module is optimized alone. Units still link correctly; only inlining of a function that stayed out-of-line in MIR and lives in another CGU is lost, which can cost a hot loop a factor of ten (below). |
| `-C lto=thin`: ThinLTO across the crate and all its Rust dependencies, std included | asked for (Cargo `lto = "thin"`) | Refused (below) |
| `-C lto=fat`: one module of the crate and all its Rust dependencies | asked for (Cargo `lto = true` / `"fat"`) | Refused (below) |
| `-C linker-plugin-lto`: bitcode in objects, LTO in the linker | asked for | Not supported: zrust writes machine code only. On the measuring host stock rustc's link fails as well (Apple's linker has no plugin for this LLVM). |

## `-C lto=thin` and `-C lto=fat`: refused

With either, rustc links a program, a dylib, a cdylib or a static library **without** the objects of the Rust
crates it uses, std included, because LTO is supposed to have put their code into the crate's own module
(`are_upstream_rust_objects_already_included` in rustc's `compiler/rustc_codegen_ssa/src/back/link.rs` at the
pinned `20fe935d5`). zrust runs no LTO and has no bitcode of other crates to run it on (rlibs it builds hold machine
code, and the ZRMIR is not kept), so that link failed with undefined symbols of the dependencies and std. zrust now
stops before compiling such a crate:

```
error: zrust: `-C lto=fat` is not supported: the link would leave out the code of every other crate, std included,
which LTO is meant to have brought in, and ZRust runs no LTO; build with `-C lto=off` (Cargo: `lto = false`)
```

An rlib asked for LTO links nothing and builds as before, so a Cargo profile with `lto` still compiles every
library, and stops at the first binary. A bare `-C lto` and `-C lto=yes` are fat LTO to rustc and are refused with
the same message, naming `lto=fat`. A dylib is refused by zrust before stock rustc's own
`lto cannot be used for dylib crate type without -Zdylib-lto` error could appear. `build.zig` tests a program with
`fat`, `thin` and a bare `-C lto`, a static library with `thin`, a cdylib with `fat` and an rlib with `fat`
(`addLtoRefusalTests`).

## Opting in to optimization across units

**`-C codegen-units=1`** (Cargo: `codegen-units = 1`) is the opt-in that works today and needs nothing new: rustc
puts the whole crate in one CGU, LLVM optimizes it as one module, and every function of the crate can be inlined
into every other. Linkage, panics and unwinding, debug info and the link are those of a one-unit stock build;
`tests/multi-crate` checks the output against stock rustc. It is LLVM's: zjit compiles only unoptimized builds, so
strict native builds (`ZRUST_BACKEND=zjit`, opt level 0) neither change nor need LLVM. The cost is parallelism, and
under `-C incremental` a one-unit crate is compiled whole after any edit.

What it wins: `units_bench.rs` calls, in its hot loop, a function of another module that checks its argument. rustc's
MIR inliner leaves the call, so with sixteen units zrust's program takes 0.95 s, and with one 0.09 s, as fast as stock
rustc's with either (`perf/2026-12-t28-cross-cgu.md`). Only a crate rustc does split shows it: unless told a number,
rustc merges the units of a small crate into one.

Not implemented, and why:

- **Merging the LLVM modules of a crate in `zrust-codegen`** (Forge's crate-wide optimization): one codegen unit
  gives LLVM the same module without any code of ours. A merge of our own would also have to give rustc one object
  per CGU or change what the shim reports, and would turn off reuse under `-C incremental`.
- **ThinLTO through the LLVM half**: needs summaries and bitcode of every unit, which zrust does not keep, and
  is the question of doing by default what one unit does on request: stock rustc runs it for every optimized crate of
  more than one unit, so such a crate built with zrust's defaults can be slower than stock's.
- **Cross-crate LTO**: needs every upstream crate's code as IR. A serialized form would be either LLVM bitcode in
  rlibs (an LLVM dependency of every build, including native ones) or ZRMIR in rlibs (an IR format for upstream
  crates, std's included, which are prebuilt by stock rustc and hold no ZRMIR). Neither fits a strict native build
  without LLVM; both are left for a design of their own.

## Unsupported paths

Checked against stock rustc on Apple Silicon at `69947b8` (pinned nightly `20fe935d5`, zjit `bb4c7bb`), at
`-C opt-level=2` and at level 0, with zrust's default code generator and with `ZRUST_BACKEND=llvm` (both behave
the same). The program printed what stock's printed, and every library zrust built defined its `#[no_mangle]`
function. A program built without LTO against each rlib ran correctly: no symbol was silently lost.

| Path | Stock rustc | zrust |
| --- | --- | --- |
| `-C lto=fat`, `-C lto=thin`, `-C lto`, `-C lto=yes` for a program, a static library or a cdylib | Builds | Refused with the message above |
| the same for a dylib | Error: needs `-Zdylib-lto` | Refused with the message above |
| the same for an rlib | Builds, with bitcode | Built as without LTO: machine code only |
| `-C lto=off`, `-C lto=no` | Builds | Builds |
| `-C linker-plugin-lto`, alone or with `-C lto=thin`, for a program, cdylib or dylib | The link fails on this host (Apple's linker has no plugin for this LLVM) | The link fails the same way |
| the same for an rlib or a static library | Builds bitcode; a program linked against the rlib fails as above | Builds machine code **without a diagnostic**; a program linked against the rlib runs |
| `-C embed-bitcode=yes` | Builds | Builds; no bitcode is written, and nothing reads it without LTO |
| `-C embed-bitcode=no` with any `-C lto` | Error: incompatible options | The same error (rustc's own) |
| Crate-local ThinLTO | Runs for optimized builds with more than one CGU | Not run; each unit optimized alone |
