---
title: Workspace path remapping and the crate cache
tags:
  - zrust
  - guide
---

# Workspace path remapping and the crate cache

Forge's store keys a crate by its sources with the workspace root remapped, so a
second git worktree hits the same entries. ZRust's object cache keyed ZRMIR that
still held absolute paths, so a second checkout was a miss. This page is the
experiment that copies the idea: remap under Cargo, and optionally skip rustc
when a crate's outputs are already on disk.

## What changed

- **`ZRUST_RELOCATE_WORKSPACE`**. The driver adds
  `--remap-path-prefix=<workspace>=.` and `-Zremap-cwd-prefix=.` so debug info,
  panic messages and ZRMIR do not name the real checkout. On when
  `ZRUST_CRATE_CACHE` or `ZRUST_OBJECT_CACHE` is set, or when the value is
  `1`/`on`/`true`. Off when the value is `0`/`off`/`false`, when the command
  line already remaps, or when Cargo did not set `CARGO_MANIFEST_DIR` (a
  standalone `zrust rustc` / `zrust build` keeps real paths).
- **`ZRUST_CRATE_CACHE=<dir>`**. After a successful rustc that emits `link` or
  `obj`, the driver stores the matching files from `--out-dir` under a BLAKE3 of
  everything the crate is compiled from (below). A later rustc with the same key
  restores those files and does not run rustc. Unset, empty, `0` or `off` leaves
  the cache off. A miss never fails the build.

`scripts/bench_cargo.py --cross` sets both `ZRUST_OBJECT_CACHE` and
`ZRUST_CRATE_CACHE` under the trial's storage so a second copy of the sources
into an empty target can hit them.

## What the key holds

The key is made before rustc runs, so it holds what can be known then:

- the remapped arguments, and the contents of every `--extern` crate. The metadata
  of a crate holds a hash of each crate below it, so a change anywhere in the
  dependency graph reaches the key;
- the files of the package, without `target` and `.git`; those of `OUT_DIR`; and
  the native libraries in `-L` directories of the workspace or the target
  directory;
- `CARGO_PKG_*`, `CARGO_MANIFEST_DIR`, `CARGO_MANIFEST_PATH`, `CARGO_CRATE_NAME`,
  `CARGO_BIN_NAME` and `OUT_DIR`, with the workspace and the target directory
  replaced by placeholders;
- `ZRUST_BACKEND`, `ZRUST_DEV_UNIT`, `ZRUST_ZRMIR_ONLY`, and stamps of
  `zrust-codegen` and `ZRUST_RUSTC`.

After a compilation rustc's dep-info says what was read. The crate is not stored
when that names a file outside the package and `OUT_DIR` (`include_str!("../../x")`),
another environment variable (`cargo:rustc-env`, `option_env!`), or when the key is
no longer the one from before the compilation. An input that cannot be read, or a
response file (`@path`), leaves the crate out of the cache as well.

Files are stored as rustc wrote them; only the dep-info and rustc's messages have
the paths of the checkout replaced, and only where the path ends there: a sibling such as
`/w/app-target` beside `/w/app` keeps its name. A crate that reads `CARGO_MANIFEST_DIR`, or
whose outputs name the workspace or the target directory (debug information of a
linked program on macOS, for one), is stored for its own checkout and compiled again
in another.

## Enable and disable

```sh
# Remapping is on when a cache is set. Force it without a cache, or turn it off:
ZRUST_RELOCATE_WORKSPACE=1 RUSTC=$PWD/zig-out/bin/zrust-rustc cargo build
ZRUST_RELOCATE_WORKSPACE=0 ZRUST_CRATE_CACHE=$PWD/.zrust-crates RUSTC=$PWD/zig-out/bin/zrust-rustc cargo build

# Crate cache, for a second worktree of the same sources:
export ZRUST_CRATE_CACHE=$PWD/.zrust-crates
RUSTC=$PWD/zig-out/bin/zrust-rustc cargo build
# In the other worktree, the same ZRUST_CRATE_CACHE and a new CARGO_TARGET_DIR.
ZRUST_CACHE_VERBOSE=1 RUSTC=$PWD/zig-out/bin/zrust-rustc cargo build
# stderr: zrust: crate cache: hit <crate>
```

The object cache (`ZRUST_OBJECT_CACHE`) is unchanged: it still skips codegen for
a ZRMIR that was compiled before. Remapping makes that ZRMIR the same across
checkouts; the crate cache skips rustc as well.

## Test

```sh
python3 -m unittest scripts.test_bench_cargo
zig build test
# The driver tests in src/workspace_path.zig and src/crate_cache.zig, and
# scripts/test_crate_cache.py (two copies of a tiny crate, second is a hit; a
# crate whose inputs changed is not).
python3 -B scripts/test_crate_cache.py
```

## Limitations

- The crate cache is off unless `ZRUST_CRATE_CACHE` names a directory. A timed
  clean build that left it on would leak hits across rounds.
- Only invocations that emit `dep-info` with `link` or `obj`, as Cargo's do, name
  `--out-dir` and `--crate-name`, and are not `--print` are stored. `cargo check`
  is not.
- A path of the checkout in a compressed part of an output is not seen, and is
  restored as it is. ZRust and rustc write none by default.
- A file or a variable that a procedural macro reads without telling rustc is not
  seen either, as in Cargo.
- rustc's stdout and stderr are buffered until it exits when the crate cache is
  on, so they can be stored. Without the cache the driver still replaces itself
  with rustc.
- Remapping does not rewrite build-script `OUT_DIR` contents. A crate whose
  build script embeds the checkout path in generated sources will miss in another
  checkout.
- `zrust cargo prepare` / `ZRUST_CARGO_SETS` still keys the workspace path, so a
  prepared set does not move between worktrees. The crate cache is the portable
  path for `RUSTC=zrust-rustc` on Linux, where `zrust cargo` does not run.
- Native `-O3` / release codegen is still LLVM. The crate cache does not make
  optimized code faster than Forge's backend; it only skips a compile that was
  already done.

The [review notes of Dec 27](review/2026-12-27-review-notes.md) describe how a sibling's name was rewritten before.
