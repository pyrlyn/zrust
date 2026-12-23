---
title: Architecture
tags:
  - zrust
  - architecture
---

# Architecture

ZRust is three programs (two of them installed under a second name) and two libraries around a stock `rustc`. The frontend and the linker step are rustc's; the
driver and the code generator are Zig; one thin Rust crate connects them.

```mermaid
flowchart TD
    user["zrust build / rustc / cargo"] --> driver["zrust (driver, src/main.zig)"]
    driver -->|"exec, -Zcodegen-backend=libzrust_shim"| rustc["pinned nightly rustc<br/>parse, typeck, MIR, borrowck, mono"]
    rustc --> shim["zrust_shim (shim/, Rust)<br/>CodegenBackend"]
    shim -->|"ZRMIR, one module per codegen unit<br/>binary stream on stdin"| codegen["zrust-codegen (src/codegen_main.zig)"]
    codegen --> zjit["zjit lowering<br/>src/codegen/zjit.zig"]
    codegen -->|"loaded on demand"| llvm["libzrust_codegen_llvm<br/>src/codegen_llvm.zig + libLLVM-22"]
    zjit --> objects[".o files"]
    llvm --> objects
    codegen <--> cache["object cache<br/>ZRUST_OBJECT_CACHE"]
    objects --> link["rustc link_binary<br/>system linker"]
    objects -.->|"JIT mode, Apple Silicon"| jit["zrust-jit-ld / zrust-jit<br/>src/jit/"]
```

## Components

| Component | Built from | Role |
| --- | --- | --- |
| `zrust`, `zrust-rustc` | `src/main.zig` | Driver. Finds the shim and `zrust-codegen` next to itself, sets `ZRUST_CODEGEN`, and replaces itself with the pinned nightly's rustc. `zrust-rustc` is the same binary under the name Cargo's `RUSTC` needs. |
| `libzrust_shim` | `shim/` | rustc codegen backend. Translates the mono items of each codegen unit into ZRMIR, starts `zrust-codegen`, and gives rustc the objects to link. |
| `zrust-codegen` | `src/codegen_main.zig` | Code generator. Decodes and validates ZRMIR, chooses zjit or LLVM for each unit, writes object files. |
| `libzrust_codegen_llvm` | `src/codegen_llvm.zig` | The half of `zrust-codegen` that calls LLVM, loaded the first time a build needs it. |
| `zrust-jit`, `zrust-jit-ld` | `src/jit_main.zig` | Opt-in JIT mode: a linker stand-in that writes a launcher, and a runner that links the objects in memory. |

[Modules](Modules.md) lists the source files behind each one.

## Flow of one compilation

1. **Driver.** `zrust rustc`, `zrust build` and `zrust-rustc` all end in `runRustc` (`src/main.zig`). It resolves
   `../lib/libzrust_shim` and `zrust-codegen` relative to its own path, decides whether the crate is compiled
   incrementally (`src/incremental.zig`), adds the rule for exported symbols of an executable on Apple targets
   (`src/executable_exports.zig`), and executes rustc with `-Zcodegen-backend=<shim>`. The rustc path was found by
   `rustup which` when ZRust was built; `ZRUST_RUSTC` overrides it.
2. **rustc frontend.** Unchanged: parsing, macro expansion, type checking, MIR, borrow checking, monomorphization and
   the split into codegen units.
3. **Shim.** `codegen_crate` in `shim/src/backend.rs` encodes each codegen unit (`shim/src/encode.rs`) as a ZRMIR
   module. In a build the modules go to one `zrust-codegen` process per crate as a binary stream on its standard
   input (`--stdin`, or `--stdin-indexed` with each unit's position when a parallel frontend encodes them out of order),
   with `--threads` taken from rustc's jobserver. Units that rustc's incremental data shows as
   unchanged are neither encoded nor compiled again.
4. **Code generator.** `zrust-codegen` reads each module (`src/zrmir/`), looks it up in the object cache if
   `ZRUST_OBJECT_CACHE` is set (`src/object_cache.zig`), and otherwise compiles it. `src/codegen/compile.zig` picks
   the code generator according to `ZRUST_BACKEND`.
5. **Link.** The shim's `link` calls rustc's own `link_binary`, so linking, archives and metadata are rustc's.

## ZRMIR

[ZRMIR](ZRMIR.md) is the only interface between the Rust side and the Zig side. A module carries monomorphic MIR
bodies, types, layouts, function ABIs, constants and global memory, plus the target, CPU and optimization level it
is to be compiled for. The data model is declared twice and both follow the specification: `shim/src/zrmir.rs`
(writing) and `src/zrmir/schema.zig` (reading). It has two encodings: canonical JSON for files, `--check` and
dumps, and a binary form for builds (`shim/src/binary.rs`, `src/zrmir/binary.zig`).

## Two code generators

- **zjit** (`src/codegen/zjit.zig`, `src/codegen/zjit/body.zig`) lowers a unit to the IR of the zjit package, which
  writes a Mach-O or ELF object for AArch64 or x86-64. It handles unoptimized objects only and refuses what it does
  not implement, with a named reason.
- **LLVM** (`src/codegen/module.zig`, `function.zig`, `emit.zig` and their neighbours) lowers a unit to an LLVM
  module, runs the pass pipeline of the module's optimization level and writes the object.

`ZRUST_BACKEND` selects between them: `auto` (default), `llvm`, `zjit`, `zjit-debug`. The table is in
[ZJIT](ZJIT.md), "Which code generator runs".

## Design decisions

These are recorded with their reasons in [plan/README.md](../plan/README.md) ("Decisions") and in the module
comments of the files named:

- **Code generation runs out of process.** rustc carries its own LLVM (a different version from ZRust's LLVM 22),
  and the two never share a process: the shim spawns `zrust-codegen`.
- **Layouts and ABIs come from rustc.** LLVM is never asked to lay out a type; a value that is not a scalar is so
  many bytes (`src/codegen/types.zig`), and pass modes are spelled the way rustc's LLVM backend spells them
  (`src/codegen/abi.zig`), so objects link against the prebuilt `std`.
- **A module says how to compile itself.** Target, CPU, features and optimization level are fields of the ZRMIR
  module, so `zrust-codegen` takes only `--in`, `--out` and `--emit`.
- **LLVM is loaded on demand.** Loading libLLVM is most of what a launch of `zrust-codegen` costs, and most launches
  of a build compile nothing with it (`src/codegen/llvm_library.zig`, `src/codegen/llvm_abi.zig`).
- **Refuse, never approximate.** An unimplemented construct is an error naming the function, block and statement.
- **LLVM's verifier runs in tests, not in builds** (`ZRUST_VERIFY_IR`).

## Cargo and JIT mode

`zrust cargo` (`src/cargo.zig`, Apple Silicon only) runs the pinned toolchain's Cargo with `RUSTC` set to
`zrust-rustc`. A `--release` build uses LLVM. Any other build uses `ZRUST_BACKEND=zjit-debug`, its own target
directory, and can start from a [prepared set](CARGO_SETS.md) of dependency units (`src/cargo_set.zig`).

In JIT mode rustc is given `zrust-jit-ld` as its linker. It links nothing: it keeps the objects, writes a manifest
and a launcher script, and `zrust-jit` later links the objects in memory and runs `main` (`src/jit/link.zig`).
The linked image of a large program is kept beside its objects and patched after an edit (`src/jit/image.zig`).
Details: [ZJIT](ZJIT.md#jit-mode-opt-in).
