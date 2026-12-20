---
title: "ZRust frontend cache (design)"
tags:
  - zrust
  - spec
---

# ZRust frontend cache (design)

Status: design, plus step 1 (hashing and dependency graph, `src/frontend_cache.zig`). Plan entry: "Step 8" in
[`BENCH_TOKIO.md`](BENCH_TOKIO.md#toward-15-s-zjit-build-15s).

## Why

A tokio test build spends its wall time in three places (BENCH_TOKIO.md, "Toward 15 s"):

1. rustc's frontend: parsing, macro expansion, name resolution, type checking, borrow checking and MIR building,
   for tokio itself and for each of its ~190 test crates;
2. code generation, which zjit has made cheap (90% of units), and which `ZRUST_OBJECT_CACHE` skips when a unit's
   ZRMIR has been seen before;
3. linking, which JIT mode removes (opt-in).

What is left is mostly (1). rustc's own `-C incremental` cache helps only within one target directory and one
session lineage. It costs about 780 MB on this build and is keyed by rustc's internal dep-graph, which zrust cannot
read or share. The object cache starts *after* the frontend, so every build still pays for the frontend in full even
when nothing changed.

The frontend cache sits one level higher. It decides **before rustc runs** whether a crate's result is already
known, and if it is, rustc is not run at all for that crate (or, later, for that module). It works across target
directories, across clean builds and across the test executables of one package.

## Terms

- **Crate invocation**: one `rustc` command Cargo runs through `zrust-rustc` (one crate, one crate type, one set of
  flags).
- **Fingerprint**: a 32-byte BLAKE3 hash (`std.crypto.hash.Blake3`, no new dependency) of bytes in a fixed framing,
  each field prefixed with a domain tag and its length, so no two different inputs frame to the same bytes.
- **Own key** of a node: the fingerprint of the node's own inputs.
- **Key** of a node: the fingerprint of its own key and the keys of everything it depends on, in a canonical order.
  Two nodes with equal keys have equal outputs. That is the cache's only correctness argument, so everything rustc
  reads has to be in a key.

## 1. Change tracking

### 1.1 Inputs of a crate invocation

Every input of a crate invocation is hashed into its own key:

| Input | How it is found | Hashed as |
| --- | --- | --- |
| Source files | rustc's dep-info (`--emit=dep-info`): every file rustc read, `include!`/`include_str!`/`include_bytes!` included | path relative to the package root, and contents |
| Environment that the crate reads | dep-info `# env-dep:` lines (`env!`, `option_env!`) | name and value (or "unset") |
| Flags | the rustc command line, normalised: `--out-dir`, `-C extra-filename`, `-C metadata` and the json/diagnostic flags dropped (they name outputs, not inputs); `--extern` handled as dependencies | the remaining arguments, in order |
| Dependencies (`--extern name=path`) | the metadata (`.rmeta`) each names | the dependency's **key** if zrust built it, otherwise the contents hash of the rmeta |
| Toolchain | the pinned nightly (`rustc -vV` commit hash), the sysroot's `std` rmeta hashes | as strings and hashes |
| zrust itself | `zrust-codegen --version` and the shim's build id | as strings |
| Target | target triple, `-C target-cpu`, `-C target-feature`, `SDKROOT`/deployment target on macOS | as strings |
| Build-script outputs | `OUT_DIR` contents that the crate includes (they appear in dep-info), `cargo:rustc-cfg`/`rustc-env` (already on the command line or in the environment) | through the rows above |

A file's contents hash is cached by `(path, size, mtime, inode)` so an unchanged file is not read again (stat
first, hash on mismatch). Like Cargo, the cache trusts mtime only as a hint: on a hint mismatch it re-hashes, and
the contents decide.

### 1.2 The graph

Nodes are crate invocations (step 1-3) and, later, modules inside a crate (step 4). An edge `a -> b` means "a reads
b's output": `--extern`, or for modules, `use`/path references found in the HIR (module granularity needs the
frontend; see 2.3).

The **key** of a node is computed bottom-up:

    key(n) = H("key" | own(n) | key(d1) | key(d2) | ...)   with d1, d2, ... sorted by their keys

Sorting by key (not by name or discovery order) makes the key independent of the order Cargo lists `--extern`.
Crates form a DAG. Modules can form cycles (`a` uses `b`, `b` uses `a`), so the graph code works on strongly
connected components (Tarjan): all nodes of a component share the component's key, computed from the own keys of
its members (sorted) and the keys of the components it points at.

The **dirty set** after a change is everything that can reach a changed node backwards: the changed nodes and every
node that depends on them, transitively. The graph module computes it without recomputing every key, by a reverse
breadth-first walk from the changed nodes.

## 2. What is cached

### 2.1 Step 2: whole-crate results (no rustc at all)

For a crate invocation whose key is in the cache, `zrust-rustc` does not start rustc. It copies, or better
hard-links or clones (`clonefile` on APFS, `FICLONE`/reflink where available), the outputs recorded for that key
into place:

- `.rmeta`/`.rlib` (library crates), the test executable or its JIT-mode launcher plus merged object;
- the dep-info file, rewritten to the current paths;
- the JSON artifact notifications and diagnostics Cargo expects on stderr (recorded and replayed, so warnings are
  shown again as Cargo would show them).

This is the shared artifact cache of step 6 taken to the crate level. A clean build in a new target directory, with
an unchanged tokio and toolchain, runs no rustc for any crate: the whole build becomes copies (hard links), and
Cargo's own fingerprints, which it writes after the "compilation", stay valid.

### 2.2 Step 3: post-frontend ZRMIR per codegen unit

When a crate's key misses, rustc runs, but the shim already hands each codegen unit to `zrust-codegen` as ZRMIR
bytes. Those are cached by the unit's own content hash (the object cache does this for objects today). Caching
ZRMIR as well matters for the module step: it is the post-frontend form of each unit.

### 2.3 Step 4: module granularity (needs the frontend's cooperation)

To skip the frontend for *part* of a crate, rustc would need to start from cached results of the unchanged
modules. rustc's query system can do this only through its own incremental cache. The plan is to use it, not
replace it:

- keep `-C incremental` but put its directory in the frontend cache, keyed by the crate's **dependency keys and
  flags without the sources** (the "crate lineage" key). Every target directory, clean or not, then starts from the
  last session of the same lineage, instead of from nothing;
- the module graph (from the HIR, recorded by the shim after analysis) tells which modules a change can reach. This
  is used for reporting, and for deciding whether a session is worth reusing at all: if more than a set share of
  the modules is dirty, a fresh session is cheaper than loading the old one (`stale_session_share`).

A post-frontend representation zrust owns end to end (MIR-like, serialized from `rustc_public`) is possible: the
shim already encodes every body. But it cannot replace type checking of the dirty modules, which needs rustc's
query state. It is therefore not the first goal.

## 3. Invalidation

| Change | What it resets |
| --- | --- |
| A source file's contents | the crate(s) whose dep-info names it, and everything that depends on them (dirty set) |
| A source file's mtime only | nothing, after the re-hash shows equal contents |
| A flag of one crate (`RUSTFLAGS`, features, profile settings) | that crate and its dependents; other crates' keys are untouched, so a feature change of a leaf rebuilds only the leaf and up |
| An environment variable a crate reads (`env!`) | that crate and its dependents |
| The toolchain (nightly bump) | everything: it is in every own key |
| zrust-codegen or the shim | everything (outputs are code), but step 3's ZRMIR entries stay valid when only `zrust-codegen` changed, since ZRMIR comes from the shim |
| A dependency's rmeta from outside zrust (a prebuilt `.rlib`) | the crates that `--extern` it |
| Build script output | through the dep-info files and the command line: the crates that include or read them |
| The cache's own format version | everything (the version is in every key) |

The dirty set is conservative: a comment change in tokio rebuilds all its test crates, because the cache does not
know their result is independent of it. Module granularity (2.3) is what narrows that, through rustc's incremental
session.

## 4. Target size

Today every target directory holds its own copy of everything, and each test executable holds its own copy of tokio
and its dependencies (388 MB of the 578 MB of `zrust-dynamic`). The cache reduces this in three ways:

1. **One copy of each artifact on disk.** Outputs live once, in the cache, and target directories get hard links
   or clones. Hard-linked files count once on the volume, though `du` on the target directory alone still counts
   them (`du` across both shows the truth; BENCH_TOKIO.md will report both). With `clonefile`, APFS shares blocks
   until one copy is written.
2. **No duplicate copies inside a build.** rustc writes objects to `deps/`, Cargo uplifts (hard-links) some of them,
   and on macOS the unpacked debug info keeps the objects next to the executables. Outputs restored from the cache
   are linked once into each place they are needed.
3. **Sharing across test binaries.** In JIT mode the test "executables" are launchers, and the rlibs are read in
   place by every runner, so tokio exists once instead of 190 times. With linking, step 5 below would build tokio as
   a dylib for the tests. That changes tokio's manifest, which is not done (Ivan's decision: target size stays as is).

## 5. On-disk format, location, cleanup

Location: `$ZRUST_FRONTEND_CACHE`, default `$XDG_CACHE_HOME/zrust/frontend` (`~/Library/Caches/zrust/frontend` on
macOS). Off when `ZRUST_FRONTEND_CACHE=off`. It lives outside target directories on purpose, so `cargo clean` does
not empty it and every checkout and target directory shares it.

Layout (format version 1):

    <root>/
      VERSION                     "zrust-frontend-cache 1\n"
      files/<2 hex>/<62 hex>      content-addressed blobs (outputs, recorded stderr), named by their BLAKE3
      keys/<2 hex>/<62 hex>       one entry per crate key: a small text manifest
      stat/<2 hex>/<62 hex>       the (path, size, mtime, inode) -> contents-hash cache, per directory
      lineage/<key>/              rustc incremental sessions by crate lineage (step 4)
      lock                        advisory lock (flock) for cleanup only

A key entry is line-based text, so it is easy to debug and append-only:

    zrust-frontend-cache 1
    key <64 hex>
    own <64 hex>
    dep <name> <64 hex>                       (one per --extern)
    out <relative output path> <64 hex blob>  (one per output file)
    stderr <64 hex blob>                      (recorded JSON messages)
    used <unix seconds>

Writes are atomic: write to `<name>.<pid>.tmp`, `fsync` the file, `rename` it into place. A reader that finds a key
entry whose blobs are missing treats it as a miss. Concurrent builds therefore never see half an entry and need no
lock.

Cleanup: on every Nth use (`cleanup_interval`), and when the root exceeds `ZRUST_FRONTEND_CACHE_MAX` (default
`default_max_bytes`, 10 GB), entries are evicted least recently used first (by `used`). Blobs no key entry names
are then removed. Cleanup takes the lock, so only one process cleans at a time; builds do not wait for it. Since a
cleanup deletes files, it only ever runs inside the cache root, and `zrust cache clean` / `zrust cache stats` give a
manual way to empty and inspect it.

## 6. Plan

1. **Hashing and the dependency graph** (done in this PR: `src/frontend_cache.zig`, tests in `zig build test`):
   framed fingerprints, own keys from inputs, a graph of nodes with SCC-based keys, order independence, dirty sets.
2. **Inputs of a crate invocation**: parse the rustc command line and dep-info, normalise flags, the stat cache.
   Measure: every key of a tokio build, twice from clean, must be equal; a one-line change in tokio must change
   exactly tokio's key and its dependents'.
3. **Whole-crate hits** in `zrust-rustc`: record outputs and stderr on a miss, restore by hard link or clone on a hit,
   with the format above. Measure the cold, warm and "new target directory, same sources" builds like the other
   variants (3 interleaved runs, load noted), plus the target size and the cache size.
4. **ZRMIR entries** next to the object cache.
5. **Incremental sessions by lineage** and the module graph from the shim.
6. Cleanup, `zrust cache` commands, documentation of measured results.
