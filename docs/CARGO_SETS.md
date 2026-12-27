---
title: "Prepared Cargo sets"
tags:
  - zrust
  - guide
---

# Prepared Cargo sets

A build in an empty target directory spends most of its time on crates nobody changed. `zrust cargo prepare` keeps
the compiled units of a build's dependencies in a local store. `zrust cargo build`, `run` and `test` put them into an
empty target directory, and **Cargo confirms each one with its own fingerprint** before it uses it. Apple Silicon,
native dev builds only. Release and bench builds neither keep nor use sets.

```sh
export ZRUST_CARGO_SETS="$HOME/Library/Caches/zrust/cargo-sets"
zrust cargo prepare --locked -p app --bin app          # in a checkout of the base revision
zrust cargo build --locked -p app --bin app            # later, in a clean checkout with an empty target
```

Without `ZRUST_CARGO_SETS` nothing changes. The store is a directory you own and trust. There is no server and no
network access. Delete a set, or the store, to free its space.

Sets still key the real workspace path, so they do not move between worktrees. For `RUSTC=zrust-rustc` on every
host, including Linux, [WORKSPACE_CACHE](WORKSPACE_CACHE.md) remaps that path and can skip rustc from
`ZRUST_CRATE_CACHE`.

## What is in a set

Cargo's directory of each unit (`<profile>/build/<package>/<hash>`): the library and its metadata, dep-info,
fingerprints, proc macros, and build scripts with what they printed and wrote.

- **The packages the build makes a program of are left out**, libraries included: a clean build always compiles
  them. Their build scripts are kept.
- `--external` leaves out every package of the workspace.
- **rustc's incremental sessions of those packages are kept.** `prepare` sets `ZRUST_INCREMENTAL=always` so those
  sessions exist even for crates `auto` would skip on a first compile. A later `zrust cargo` that puts a set in place
  also uses `always`, so a crate compiled again continues that session. A cold build with no set uses `auto`. An
  explicit `ZRUST_INCREMENTAL` is left alone. A clean checkout then compiles the functions an edit changed, not the
  whole package. rustc and the shim check a session themselves: one made with other flags, another rustc or another
  ZRust is not used. Other packages of the workspace have no session in a set, so an edit in one of them compiles all
  of it. `--external` keeps no session.
- Loose `.rcgu.o` files are left out. The rlib beside them has the same objects and debug information.

Cargo runs with content fingerprints (`build.fingerprint = "content"`), since a new checkout has new modification
times. A crate whose source changed after `prepare` is compiled again, and so is what depends on it.

## The key

A set is used only when all of these are the same as when it was made:

| Input | Covers |
| --- | --- |
| Toolchain pin, target, backend mode, paths and contents of ZRust's programs and shim | compiler, code generator, ABI |
| `Cargo.lock` | versions and checksums of dependencies |
| Arguments that select packages, targets, features or a profile | features |
| Cargo configuration files up to the root and in the Cargo home | flags, sources, `[env]` |
| The C compiler's path, size and time, the SDK's path and version | what build scripts compile and link with |
| `RUST*`, `CARGO*`, `ZRUST_*`, compiler variables, `PATH`, `SDKROOT` and the like | flags and undeclared inputs of build scripts. `ZRUST_INCREMENTAL` is left out: `prepare` forces `always` so the set contains sessions, and a later `zrust cargo` uses `auto`; copied units stay valid, and a crate compiled again follows the current mode |
| Paths of the workspace and of the Cargo home | debug information, `env!`, absolute paths in outputs |

The key names what Cargo cannot see. Cargo checks the rest after a hit: source contents, declared
`rerun-if-changed` and `rerun-if-env-changed` inputs, features and profiles of each unit, rustc's version. A build
script that reads something else without declaring it is as stale here as in any Cargo target directory.

A miss says why, by comparing with the closest set:

```text
zrust: no prepared Cargo set: changed since the closest set: Cargo.lock, $RUSTFLAGS
```

Values of variables are stored and shown only as hashes and names.

`prepare` reads these inputs before it starts Cargo and again when Cargo is done. Where they differ, the artifacts may
have been built from either version, so it saves no set and says which input to look at:

```text
zrust: cannot prepare a Cargo set: Cargo.lock changed during the build, run it again
```

## Integrity

The manifest has the BLAKE3 hash of every file and ends with one of its own. Each file is hashed **after** it is put
in place. One that differs makes the whole set a miss: the set is renamed to `<key>.rejected` and Cargo compiles
everything. An object of the LLVM backend put in place of a native one is found this way. A set that cannot be
installed for another reason, such as a full disk, is kept, and the build goes on without it. The target directory gets
its name only once it is complete, so an interrupted build never leaves half of one.

Libraries, metadata and proc macros of external packages, and the objects and query caches of sessions, are hard links
into the store: builds that start from links were 2 to 4 seconds faster than from clones, whose pages are not cached.
rustc and the linker replace these files instead of writing into them, and the next use of the set checks them again.
The rest is one APFS clone of a directory. Each proc macro is also mapped as code once, on the threads that check the
files: the system examines a library at its first mapping, and rustc would wait for that one library after another. Keep
the store on the volume of the target directories, otherwise every file is copied.
