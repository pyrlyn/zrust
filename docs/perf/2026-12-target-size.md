---
title: "Target directory size: where the bytes of a tokio test build go, and what brings it to 200 MB"
tags:
  - zrust
  - research
---

# Target directory size: where the bytes of a tokio test build go, and what brings it to 200 MB

Research for T22.7. Nothing in the code generator changes with it; `scripts/target_size.py` is new and only measures.

The goal the owner set: the `target` directory of the tokio test build takes at most 200 MB, with debug information
and incremental compilation on.

## Answer

- Today the directory is **1,896 MB** with zrust and 2,272 MB with stock rustc (same compiler, LLVM backend).
- **200 MB is not reachable while rustc's own incremental cache is on.** rustc writes 724 MB of dependency graphs and
  query caches for the 194 crates of the build. No part of zrust touches those files, they compress only 2 times,
  and they alone are 3.6 times the budget.
- Everything else is 1,172 MB. Flags and one change of build layout, with no code change, bring it to **526 MB**
  (518 MB when incremental compilation is off). The changes in zrust and zjit found here are worth an estimated 40 to
  90 MB more.
- Below about 400 MB needs something of another kind: files stored compressed by the file system (estimated at
  135 MB for the 518 MB build, not measured on a file system), or tests that are not linked into 194 executables.
- So the realistic steps are 1.9 GB → 1.2 GB (flags, rustc's cache kept) → 0.5 GB (rustc's cache off, zrust's object
  cache in its place) → 0.4 GB (zrust and zjit changes) → about 0.14 GB (compression, estimated).

## Method

Machine: Apple M3 Max, macOS 27.0.1, Apple `ld` 27106.1. zrust at `3493e6f` (zjit v0.4.0), rustc 1.102.0-nightly
(`20fe935d5`, 2026-11-23) for both zrust and stock, Cargo 1.100.0 unless a row says the nightly Cargo
(1.102.0-nightly, `ae8f06eb4`). tokio at `0dfdc6ac`.

The build is the benchmark of `docs/BENCH_TOKIO.md` with incremental compilation on, into an empty target directory:

```sh
CARGO_INCREMENTAL=1 RUSTC=zig-out/bin/zrust-rustc CARGO_TARGET_DIR=<dir> \
  cargo test -p tokio --features full --lib --tests --no-run
python3 scripts/target_size.py kinds <dir>
```

The test profile asks for full debug information; on macOS it stays in the object files (`split-debuginfo=unpacked`),
and an executable holds a debug map that names them.

Sizes are the bytes of the files in MB of 10^6 bytes, a file with several hard links counted once (rustc links the
objects of an incremental build into its incremental directory and back). `du` counts allocated blocks and says
1,927 MB for the 1,896 MB build. Two builds of the baseline gave 1,896.0 and 1,896.1 MB, so each figure is one build.
Build times are from the same single runs on a loaded machine and are not a result of this report.

## Where the bytes are

| Kind of file | Written by | zrust, MB | Stock rustc, MB |
| --- | --- | ---: | ---: |
| rustc's incremental data (`dep-graph.bin`, `query-cache.bin`) | rustc | 723.9 | 715.4 |
| Test and build-script executables (199) | the linker, from the code generator's objects | 709.5 | 586.4 |
| Object files (11,440 with zrust) | the code generator | 285.7 | 773.6 |
| `.rlib` | rustc, from objects and metadata | 100.5 | 127.1 |
| `.rmeta` | rustc | 43.3 | 43.3 |
| Proc-macro `.dylib` | the linker | 24.5 | 17.2 |
| Fingerprints, dep-info, build-script output | Cargo | 8.7 | 8.7 |
| **Total** | | **1,896.0** | **2,271.8** |

With `CARGO_INCREMENTAL=0`: 1,133.6 MB with zrust, 1,209.9 MB with stock rustc.

zrust's object files are already 2.7 times smaller than LLVM's, because zjit writes functions and line tables and no
type descriptions. Its executables are 21% larger.

### rustc's incremental data, 724 MB

| File | Files | MB | After zlib over the whole file |
| --- | ---: | ---: | ---: |
| `dep-graph.bin` | 194 | 553.9 | 306.4 (1.8 times) |
| `query-cache.bin` | 194 | 169.2 | 48.2 (3.5 times) |
| `work-products.bin` | 194 | 0.9 | 0.5 |

Five crates hold 267 MB of it (tokio's unit tests 88.7, `rt_common` 76.7, tokio 65.6, `task_local_set` 18.0,
`rt_threaded` 17.6); the other 189 crates hold 457 MB. The median crate
holds 1.9 MB. A dependency graph is mostly
fingerprints, which do not compress.

### Executables, 710 MB

| Part | zrust, MB | Share | Stock, MB |
| --- | ---: | ---: | ---: |
| Code (`__TEXT,__text`) | 296.7 | 41.8% | 192.3 |
| Symbol names (string table) | 184.6 | 26.0% | 164.4 |
| Debug map entries (stabs) | 73.5 | 10.4% | 62.9 |
| Exports trie | 45.2 | 6.4% | 45.0 |
| Other symbol table entries | 27.4 | 3.9% | 19.0 |
| `__eh_frame`, `__gcc_except_tab`, `__unwind_info` | 36.5 | 5.1% | 64.4 |
| Constants, C strings, code signature, the rest | 45.7 | 6.4% | 38.4 |

- 40% of an executable is names and the entries that carry them. 159.3 MB of the names are Rust symbols in the v0
  mangling, about 154 bytes each.
- zjit's code is 54% larger than LLVM's unoptimized code.
- Every executable exports its global symbols, which nothing uses in a test binary: 45 MB.
- zjit names its own constants and tables (`__zjit_alloc_N`, `__zjit_const_N`, `zjit.lsda.N`), and those names reach
  every executable: 528,813 symbols and 380,637 stabs, 14.6 MB of entries and 8.4 MB of names. LLVM gives such data
  assembler-local names, which never leave the object file.
- 194 executables each link their own copy of tokio and its dependencies. The median executable is 3.9 MB.

### Object files, 286 MB

| Part | MB | Share |
| --- | ---: | ---: |
| Symbol names (string table) | 88.8 | 31.1% |
| Code | 60.9 | 21.3% |
| `__debug_info` | 51.4 | 18.0% |
| Relocations | 19.3 | 6.8% |
| `__debug_line` | 18.7 | 6.5% |
| Headers and load commands | 12.0 | 4.2% |
| Symbol table entries | 10.3 | 3.6% |
| `__compact_unwind`, `__gcc_except_tab` | 10.7 | 3.7% |
| The rest | 13.6 | 4.8% |

`__debug_info` is names again: zjit describes a function as its mangled name written in place (`DW_FORM_string`), its
start and its length. So each function's name is in its object file twice, once in the symbol table and once in the
debug information.

### `.rlib`, 100 MB

50.8 MB is a copy of the metadata that the `.rmeta` files beside them also hold, 12.4 MB code, 11.5 MB symbol names,
5.7 MB archive symbol indexes.

## Levers tried without changing code

Each row is one build with zrust and incremental compilation on, one setting changed from the baseline of 1,896.0 MB.

| Setting | Total, MB | Change, MB | What it costs |
| --- | ---: | ---: | --- |
| `CARGO_INCREMENTAL=0` | 1,133.6 | −762.4 | no incremental rebuilds by rustc |
| tokio built as a `dylib`, `-C prefer-dynamic` | 1,442.8 | −453.2 | a line in the manifest of the library under test; tests need the library path at run time (`cargo test` sets it) |
| `strip = "symbols"` | 1,601.7 | −294.3 | no debugging, no names in backtraces |
| `debug = 0` | 1,638.8 | −257.2 | no debug information |
| `-C symbol-mangling-version=legacy` | 1,712.4 | −183.6 | needs `-Zunstable-options` on this nightly; names lose their generic arguments |
| `-C prefer-dynamic` (the standard library only) | 1,785.1 | −110.9 | tests need the toolchain's library path at run time |
| `strip = "debuginfo"` | 1,798.5 | −97.5 | no debug map, so no debugging |
| Nightly Cargo, which keeps metadata out of `.rlib` files | 1,844.1 | −51.9 | a Cargo newer than the benchmark's |
| `codegen-units = 16` | 1,851.7 | −44.3 | rustc reuses larger units, so an incremental rebuild recompiles more |
| `-Wl,-no_exported_symbols`, with `--target` so that proc macros keep their exports | 1,891.8 | −45.1 against 1,936.9 | nothing can look a symbol up in the executable at run time |
| `-Wl,-x` (no local symbols in linked files) | 1,863.7 | −32.3 | not checked: whether panic backtraces keep their names |
| `debug = "line-tables-only"` | 1,897.6 | +1.6 | zjit writes the same debug information at both levels |
| `split-debuginfo = "packed"` | 3,660.4 | +1,764.4 | a `.dSYM` per executable, each with all the debug information |

All of them together that keep debugging (tokio as a `dylib`, `-C prefer-dynamic`, legacy mangling, `-Wl,-x`, nightly
Cargo; `-no_exported_symbols` left out because one `RUSTFLAGS` would also strip the exports of the tokio library):

| Build | Total | Executables | rustc's data | Objects | `.rlib` | `.rmeta` | `.dylib` | Other |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Baseline | 1,896.0 | 709.5 | 723.9 | 285.7 | 100.5 | 43.3 | 24.5 | 8.7 |
| All, incremental on, `codegen-units = 16` | 1,206.9 | 205.0 | 680.5 | 205.9 | 36.2 | 43.3 | 27.3 | 8.7 |
| All, incremental off | 517.9 | 203.0 | 0 | 200.5 | 35.1 | 50.8 | 27.3 | 1.2 |

A test of the combined build runs and passes (`io_copy`, 6 tests). With tokio as a shared library the median
executable is 0.8 MB; `rt_common` stays at 28.7 MB, because its code is tokio's generic functions instantiated in the
test crate itself. Stock rustc with tokio as a `dylib` gives 1,882.0 MB (executables 205.4, objects 773.8).

### Compression by the file system

`ditto --hfsCompression` copied the directory without compressing anything on this machine (every file came out with
its full size on disk), so there is no measurement. The estimate below is zlib over 64 KiB chunks, which is how such
a file system stores a file (`scripts/target_size.py compressible`):

| Kind | Baseline, MB | Compressed | Ratio |
| --- | ---: | ---: | ---: |
| Executables | 709.6 | 183.6 | 3.9 |
| rustc's incremental data | 723.9 | 366.0 | 2.0 |
| Object files | 285.7 | 45.9 | 6.2 |
| `.rlib` | 100.5 | 32.8 | 3.1 |
| `.rmeta` | 43.3 | 19.7 | 2.2 |
| Total | 1,896.1 | 657.5 | 2.9 |

The combined build with incremental compilation on compresses to an estimated 502 MB, of which rustc's data is 364 MB.
Without rustc's data that is about 138 MB; for the 518 MB build the same ratios give about 135 MB. rustc and the
linker write new files on every build, so the compression would have to be applied again after each one.

## Levers that need code (estimates)

Sizes are measured; what a change would save is an estimate from them.

| Change | Where | Bytes it addresses | Notes |
| --- | --- | --- | --- |
| Local names for zjit's constants and tables | zjit, then a pin bump | 23.0 MB in executables, more in object files (not measured apart) | assembler-local names never reach a symbol table or a debug map |
| Do not write a function's mangled name into its debug information a second time | zjit and the shim | 51.4 MB in objects, 3.8 MB in `.rlib` files | a short name or none; what debuggers then show has to be checked. Related to candidate 9 of `2026-12-research.md` |
| No exported symbols in executables | the `zrust-rustc` driver, for `bin` and test crates | 45.2 MB (measured by flag: −45.1) | stock rustc has the same 45 MB |
| Smaller code from zjit | zjit | 104.4 MB more code than LLVM in executables | an upper bound, and a large task |
| An object cache inside the target directory, hard-linked to the objects the build keeps anyway | `zrust-codegen` | replaces rustc's 724 MB for code generation | rustc's front end runs again on every rebuild; the cost in rebuild time is not measured here |
| rustc's incremental cache only for the crates where it pays | the `zrust-rustc` driver | up to 457 MB (the 189 smaller crates) | changes what `CARGO_INCREMENTAL=1` means for a build |

## Can it be 200 MB?

| Step | MB | How it is known |
| --- | ---: | --- |
| Today | 1,896 | measured |
| Flags and tokio as a shared library, rustc's cache kept | 1,207 | measured |
| rustc's cache off | 518 | measured |
| zrust and zjit changes above, without the code size | about 430 to 480 | estimated |
| File system compression on top of 518 | about 135 | estimated, not measured on a file system |

- With rustc's incremental cache on, no: its 681 to 724 MB are outside zrust, and compressed they are still 364 MB.
- With rustc's cache off and incremental rebuilds served by zrust's object cache, 200 MB needs compression as well,
  or a build that does not link 194 executables. Flags, layout and the code changes above stop at about 430 MB.
- Without the change of layout (tokio as a shared library), the floor is far higher: 194 executables each hold a
  copy of the library.

## Candidates, in priority order

1. **Document the settings for a small target directory** in `docs/BENCH_TOKIO.md`: nightly Cargo, legacy mangling,
   `-C prefer-dynamic`, `codegen-units`, and the library under test as a `dylib`. No code; 1,896 → 1,207 MB.
2. **No exported symbols in executables** (driver): 45 MB, small, low risk.
3. **Local names for zjit's own data** (zjit): 23 MB in executables and more in objects, small.
4. **Function names once per object file** (zjit and the shim): up to 55 MB, medium; debugger output must be checked.
5. **Object cache inside the target directory** as the incremental mechanism when rustc's is off: the step from
   1.2 GB to 0.5 GB with rebuilds still reusing code; a design task, and rebuild times have to be measured first.
6. **zjit code size**: up to 104 MB, large, in zjit.

Compression is not on the list: it is outside zrust, and it is not measured.

## Not checked

- Rebuild times of any variant; only clean builds were run.
- Panic backtraces and a debugger session under legacy mangling, `-Wl,-x` and tokio as a `dylib`. One test binary of
  the combined build was run.
- How much of the names and entries in object files are zjit's local names.
- Linux: every figure is Mach-O on macOS. ELF keeps debug information and names differently.
- Whether the nightly Cargo leaves metadata out of `.rlib` files by default everywhere: here it did with and without
  `-Zembed-metadata`, and the machine's Cargo configuration has no key that this Cargo accepts.

## Reproduce

```sh
python3 scripts/target_size.py kinds <target dir>
python3 scripts/target_size.py sections <target dir> executables   # or objects, rlibs
python3 scripts/target_size.py names <target dir>
python3 scripts/target_size.py compressible <target dir>
```

Settings go in through Cargo's environment, for example `CARGO_PROFILE_DEV_CODEGEN_UNITS=16` together with
`CARGO_PROFILE_TEST_CODEGEN_UNITS=16`, or `RUSTFLAGS="-Zunstable-options -Csymbol-mangling-version=legacy"`. The
`dylib` build is a copy of the tokio checkout with `[lib] crate-type = ["dylib"]` added to `tokio/Cargo.toml` and
`RUSTFLAGS=-Cprefer-dynamic`.
