---
title: Checked MIR execution on Apple Silicon
tags:
  - zrust
  - guide
---

# Checked MIR execution on Apple Silicon

Choose a single source file for a process exit status or a [Cargo library predicate](#cargo-library-mode) for a table of Unicode results. Both modes are opt-in on Apple Silicon. Install the [pinned tools](../toolchain.md), build the separate host tool, then try the same workload in both modes.

```sh
mise install
mise run build-mir
zig-out/bin/zrust-run-mir --no-jit --trace tests/mir/compute.rs
echo "$?"  # 74
zig-out/bin/zrust-run-mir --threshold=32 --trace tests/mir/compute.rs
echo "$?"  # 74
```

The fixtures deliberately return nonzero values. Run these examples in a shell without `set -e`. The equivalent `mise run run-mir -- tests/mir/short.rs` reports the expected status 42 as a failed task. Omit `--trace` to suppress VM events. Omit the entire experiment by using the regular driver. The default build and release packages do not install this binary.

## Single-file contract

- The CLI accepts one file on `aarch64-apple-darwin`. It fixes edition 2024, one binary crate, one codegen unit, opt level 0, debug assertions on, no debug info, panic abort and overflow checks **off**. Addition, subtraction, multiplication and negation wrap in two's complement. Ordinary checked dev builds can panic on these overflows. The stock oracle uses the same flags as the experiment.
- The entry is a local `fn main()` returning unit. Normal return yields zero. The only observable boundary is the low byte of the first `std::process::exit(i32)`, including from a nested call. There is no application stdout, argv or environment access. A tool failure can share an exit code with a program. Check diagnostics and the final trace event in automation.
- Local direct functions may have zero to two arguments. The scalar subset covers `i32` and `bool`, unit and never locals, immediate values, plain local copies and moves, assignment, the arithmetic above, bitwise AND/OR/XOR, boolean negation, comparisons, `goto`, integer switches, loops, calls and returns. A frame holds at most 256 locals. Nesting is limited to 64 frames. The interpreter imposes no step limit.
- rustc checks the source, including types and borrows, with `-Funsafe-code`. The supported set is defined on emitted MIR. Syntax optimized away before export cannot be diagnosed by the VM. A projection, non-scalar local, assertion, division, drop, cleanup block, indirect or unrecognized external call, static or global assembly is refused. There is no general FFI, unwinding, async executor, thread support, dependency loader or std runtime. Treat inputs as trusted compiler inputs. This is not a sandbox.

## Cargo library mode

The runner accepts a locked Cargo workspace and a public, monomorphic Rust function with the signature `fn(char) -> bool`. Use the definition path starting with the crate name. For a checked example, set `RA` to an absolute path outside this repository. The first two commands prepare a fresh checkout and the Cargo download cache. Skip them if both are ready.

```sh
git clone --depth 1 --branch 2026-12-07 https://github.com/rust-lang/rust-analyzer.git "$RA"
rustup run nightly-2026-11-24 cargo fetch --locked --manifest-path "$RA/Cargo.toml" --target aarch64-apple-darwin
mise run build-mir
mise run run-mir -- --manifest-path="$RA/Cargo.toml" --package=parser \
  --root=parser::is_rust_whitespace --trace --threshold=32 > answers.bin
mise run test-mir-parser -- --source "$RA"
```

The binary stdout table has 1,112,064 bytes. Each byte is 0 or 1. The first input is U+0000, the last U+10FFFF. The byte at offset 0xD800 corresponds to U+E000 because Rust excludes surrogates. The VM buffers the entire table until all calls return. The `first_result` trace on stderr reports the first completed call before that write. Pass `--no-jit` to keep all local calls interpreted. The [differential test and benchmark](perf/mir-parser.md) use the same [pinned checkout](../scripts/cargo_external.py) and check every byte against a separately linked stock Rust oracle.

By default [the driver](../src/mir_main.zig) runs the pinned `cargo rustc --lib --offline --locked` on the native target with incremental compilation off. The workspace supplies the edition, dependencies, build script outputs and features. Cargo can execute trusted build scripts and proc macros. It builds dependencies normally in a separate `zrust-mir` directory under `CARGO_TARGET_DIR` (default `target`). Only the selected library gets the dump-only backend, one CGU, `-Zinline-mir=no` and the single-file optimization, assertion, overflow and panic settings. Debug info follows the workspace profile. With `--trace`, Cargo also writes a timing report.

Rust checks the entire crate. Only the selected graph must meet the VM restrictions. By default the shim looks up the directly public free function by definition path, walks every emitted block including untaken branches and checks each direct callee against local monomorphic instances. It rejects unsafe functions, unsafe blocks in the selected bodies, inlined MIR, indirect and external calls, generics, statics and unsupported terminators. Unrelated items can contain statics and unsafe code. The VM validates every exported function before execution. An invalid signature or unsupported operation produces a diagnostic and no table. The limited [native dependency option](#native-dependencies) permits two explicit sets of callees. LSP execution remains out of scope.

## Reusing checked MIR

Use `--mir-cache=DIR` for a Cargo library. It works independently of `--adapter-cache`. With a new private directory the first process checks the crate and publishes the selected MIR. The next process can skip **root rustc analysis and export**. Cargo dependency checks and compiler identity queries still run unless [a warm launch](#repeating-a-launch-without-cargo) succeeds. MIR decoding, validation, execution and any requested JIT promotion always run. Omit the flag to force a fresh root analysis. Single-file mode always runs rustc.

```sh
CACHE=$(mktemp -d)
for i in 1 2; do
  mise run run-mir -- --manifest-path="$RA/Cargo.toml" --package=parser \
    --root=parser::is_rust_whitespace --trace --threshold=32 \
    --mir-cache="$CACHE" > "parser-$i.bin"
done
cmp parser-1.bin parser-2.bin
mise run test-mir-cache -- --source "$RA"
```

On the first run expect `mir_hit=0 mir_stored=1 root_analyses=1` in `frontend_done`. On the second expect `mir_hit=1 mir_stored=0 root_analyses=0` and `export_ns=0`. The hit does not replay compiler warnings. In this example both processes promote the local leaf after 32 interpreted calls. Each records its own first `native_return` at entry 33.

### What qualifies for reuse

1. The [runner](../src/mir_main.zig) uses the [content-based Cargo settings](#invalidation) and sets itself as the workspace compiler wrapper. It requires control of the wrapper slots. The [wrapper](../src/mir/checked.zig) forwards probes and other workspace crates. Only the library invocation carrying the runner backend can supply the requested graph.
2. The key covers the [installation identity](../src/mir/adapter_key.zig), requested definition and import mode, actual compiler arguments, working directory, compiler environment and contents of explicit Rust inputs and dependency search paths. The wrapper also checks that the request survived Cargo's environment overrides. It uses the cache only when Cargo runs exactly the compiler the runner identified and passed as `RUSTC`; any other program, such as a project's `build.rustc` when the runner falls back to `rustup run`, compiles fresh because the key does not cover its bytes. JIT threshold and tracing are execution choices.
3. A miss runs the real compiler. The [input checks](../src/mir/inputs.zig) require a BLAKE3 checksum for every file in the pinned compiler's dep-info, including the crate root. Before publication the wrapper checks the bytes against rustc's observations, rejects files changed during compilation and checks the dependency set again. It retains digests for environment variables read by the crate, distinguishing an unset variable from an empty one. Every lookup repeats the content and environment checks and looks for conflicting module paths such as a newly added `foo/mod.rs` beside `foo.rs`.
4. On success the parent waits for Cargo, decodes the private stream and validates the target, profile, signatures and reachable bodies. It then atomically stores the input record and shim stream in one `.zmc` file under the same [storage and trust rules](#storage-and-trust) as the adapter. An edit can replace the entry for that invocation. A `.zmc` contains no Cargo messages, answers, VM state, JIT code or process addresses.
5. A hit goes through the same decoder, graph checks and VM. Native imports still require [artifact matching and binding](#native-dependencies). A MIR hit cannot authorize a cached library by itself.

Cargo can launch the root when metadata is available and some dependency archives are still being written. Before taking the initial fingerprint, the wrapper allows up to one second in total for archives paired with recent metadata to appear. Timing only influences when hashing starts. A change to the search set during analysis still prevents publication, even if the compiler succeeded. The [warm path](#repeating-a-launch-without-cargo) never waits for missing archives on a hit.

A damaged or stale entry triggers a fresh analysis. Unsupported command shapes, response files, procedural macro inputs, unsupported search paths and incomplete dep-info disable reuse. A successful uncached run reports `mir_hit=0 mir_stored=0`. Invalid Rust, failed Cargo commands, a changed request or unsupported MIR stop before execution. Use a trusted local project, compiler and private cache. Keep inputs stable during a launch. Cargo still controls build-script reruns and dependency freshness. The cache cannot repair missing build-script declarations or track arbitrary external state accessed by a custom compiler.

`mir_lookup_ns` includes installation identification, the wrapper's key and the lookup. Both caches share the installation work when enabled together. `mir_store_ns` covers atomic publication after graph validation. The [rust-analyzer measurements](perf/mir-cache.md) separate total startup from the portion spent in the root command.

## Repeating a launch without Cargo

Use `--warm` with `--mir-cache=DIR` in library mode. If the graph imports native functions, also supply `--adapter-cache=DIR`. Start with the [pinned checkout](#cargo-library-mode) and a built runner. These two invocations use the same private directories and separate processes.

```sh
MIR=$(mktemp -d)
ABI=$(mktemp -d)
for i in 1 2; do
  mise run run-mir -- --warm --trace --no-jit \
    --manifest-path="$RA/Cargo.toml" --package=stdx --root=stdx::char_has_case \
    --native=core-char --mir-cache="$MIR" --adapter-cache="$ABI" > "warm-$i.bin"
done
cmp warm-1.bin warm-2.bin
mise run test-mir-warm -- --source "$RA"
```

The first launch uses Cargo and reports `cargo_runs=1 warm_hit=0`. A successful publication adds `warm_stored=1`. On an unchanged, supported repeat, expect `warm_hit=1 cargo_runs=0 mir_hit=1 root_analyses=0` and, for imports, `cache_hit=1 build_ns=0` at `native_bound`. The runner spawns no compiler, linker or discovery process. It still executes the complete table. Omit `--warm` to let Cargo check the project on every launch while retaining the other caches.

For native imports, the runner publishes a new `.zmw` index only after an adapter cache hit or a successful `.zma` write. If that write fails, the loaded adapter still serves the current launch. The runner reports `cache_stored=0 warm_stored=0` and leaves any previous index untouched. While the adapter is missing, the next launch goes through Cargo and can reuse independently verified MIR.

### What the runner checks before dispatch

- After a successful Cargo run, graph validation and any required binding, the [runner](../src/mir_main.zig) can publish a private [index](../src/mir/warm.zig) in the MIR directory. A `.zmw` entry binds the full `.zmc` contents to the wrapper's input record, a filtered Cargo artifact list and the expected adapter key. These entry types share [storage and trust rules](#storage-and-trust). No answers, loaded addresses or JIT mappings cross the process boundary.
- Before calling Cargo or querying rustc, the runner checks the request, working directory, manifest, package, root, import, cache paths and a digest of the entire inherited environment. Even unrelated environment changes may cause a miss. It rechecks the [installation](../src/mir/adapter_key.zig) using the recorded probe replies, current files, rustup resolution and settings, pinned Cargo, compiler, sysroot libraries, developer tools and SDK selection.
- The [project check](../src/mir/project.zig) covers workspace discovery, manifests, the lockfile, Cargo configuration, root and dependency source checksums, environment inputs and Rust artifacts. Keep the target directory and dependency dep-info available. The check can reject an unrelated change, including a new directory or Rust file. An mtime-only touch of an unchanged source between runs is fine.
- A hit still decodes and validates the graph. For imports, the loader must match the recorded Cargo artifact, reconstruct the expected key from current snapshots, read the checked adapter and repeat its symbol and loader checks. A missing, damaged or stale entry returns control to the ordinary Cargo path **before execution**. That path can reuse an independently verified MIR or adapter. No retry occurs after dispatch starts.

### Limits and trace fields

The fast path accepts a locked workspace rooted at the supplied manifest with local members under that root and inspectable crates.io libraries. The only supported build scripts are the [pinned sources](../src/mir/project.zig) of `libc 0.2.191` and `crossbeam-utils 0.8.21` used here. Other scripts, procedural macros, unsupported Cargo config such as includes or source overrides, and incomplete input evidence prevent publication. Look for `warm_stored=0` on a miss. An unsafe cache directory or invalid program still fails. Use trusted, stable project inputs, installations, compiler wrappers and private storage. Arbitrary external state read by a wrapper is outside the contract.

For `--warm`, `frontend_done` records time through receipt of the MIR envelope. The runner defers reporting the event until it knows whether validation and binding succeeded. On a hit, `warm_lookup_ns` runs through that envelope and `mir_lookup_ns` is zero. On a miss they measure the attempted lookup and ordinary checked path separately. `warm_store_ns` measures index preparation and publication after binding. See [repeat launches on rust-analyzer](perf/mir-warm.md) for separate costs of binding, dispatch and promotion.

## Rechecking edits without Cargo

For edits in the selected crate, add `--recheck` to `--warm` on **both** the initial launch and the restart. This library-only option uses a separate cache key. It can skip Cargo when an existing Rust source of the selected library changes. It always sends the changed crate through rustc, including type and borrow checking. The runner does not try to classify Rust syntax or prove that only the body changed.

```sh
MIR=$(mktemp -d)
mise run run-mir -- --warm --recheck --mir-cache="$MIR" --trace \
  --manifest-path="$RA/Cargo.toml" --package=parser \
  --root=parser::is_rust_whitespace --threshold=32 > answers.bin
mise run test-mir-recheck -- --source "$RA"
```

After editing the local leaf, repeat only the `mise run run-mir` command with the same environment and cache. The test automates the sequence on a private copy of the pinned checkout. For a graph with imports, keep the same `--native` and `--adapter-cache` options on every invocation. Omit `--recheck` to have Cargo handle all edits.

| Launch | `cargo_runs` | `root_analyses` | `rechecked` | `warm_hit` |
| --- | ---: | ---: | ---: | ---: |
| First run with empty caches | 1 | 1 | 0 | 0 |
| Unchanged repeat | 0 | 0 | 0 | 1 |
| Supported source edit | 0 | 1 | 1 | 0 |
| Dependency edit with `--recheck` alone | 1 | 1 | 0 | 0 |

- The [wrapper](../src/mir/checked.zig) records the eligible library command, its working directory and an environment digest in the private index. Keep this directory private even for pure MIR. Commands include local paths and feature names. Custom cfg values or nonempty rustflags can disable direct rechecks.
- The [input check](../src/mir/inputs.zig) allows changed checksums only for previously recorded `.rs` files inside the workspace. The [warm checks](#what-the-runner-checks-before-dispatch) still cover dependencies, configuration, the pinned sysroot, workspace layout and private entries. Missing evidence or a mismatch here sends the request to Cargo.
- The [direct invocation](../src/mir/recheck.zig) uses the current verified compiler and checks the saved flags, backend, disabled linker, externs and search paths. It uses a fresh private output directory, drops Cargo's JSON presentation flags and removes the directory on exit. The compiler environment must match after accounting for Cargo metadata, shell bookkeeping and rustup's pinned toolchain and library paths. The compiler must report **exactly** the expected input names and hashes, including environment reads.
- Once this rustc invocation starts, errors stop the launch. A type error, a new input such as an additional `env!` read, unsupported MIR, an incompatible import or a concurrent edit cannot fall back to an old answer. On `ChangedInputs`, use a fresh private MIR directory to seed a new index, or omit `--recheck` to have Cargo check the new input set.
- The runner validates the new reachable graph, binds any imports using only the expected adapter, then rechecks the installation, project and input evidence before execution. The [publisher](../src/mir/warm.zig) atomically replaces each file. A mixed pair of MIR and index generations misses because the index binds the complete MIR entry. An unchanged restart uses the refreshed entry. ZJIT promotion starts over in every process.

On a direct run, `warm_lookup_ns` measures the initial checks. `recheck_ns` includes isolated output setup, rustc, dep-info validation and cleanup. `export_ns` is inside that interval. `warm_store_ns` includes the final checks and index update, excluding the MIR write reported as `mir_store_ns`. See the [edit measurements](perf/mir-recheck.md) for a comparison with Cargo and with ordinary warm launches.

## Resident incremental analysis

Use `--resident` to keep the compiler alive while editing the selected library. This opt-in mode requires `--warm --recheck`, the pinned compiler executable and a predicate without native imports. Keep dependencies, configuration and the workspace layout fixed. Start a new session for other changes.

```sh
MIR=$(mktemp -d)
TARGET=$(mktemp -d)
CARGO_TARGET_DIR="$TARGET" zig-out/bin/zrust-run-mir --trace --resident \
  --mir-cache="$MIR" --warm --recheck --manifest-path="$RA/Cargo.toml" \
  --package=parser --root=parser::is_rust_whitespace > answers.bin
```

Press Return once for the initial table. Wait for `mir result`, edit a function body, then press Return again. Send EOF to stop. Each single LF byte on stdin requests one complete 1,112,064-byte table on stdout. Diagnostics and trace events go to stderr. A client using pipes should drain both streams. The [example client](../scripts/mir_resident.py) uses a temporary file for stdout.

- With empty caches, the first request runs Cargo to establish the command, then runs the [worker](../shim/src/bin/zrust-mir-rustc.rs) once to prime its private graph. This costs two root analyses. Even with a valid warm receipt, a new session primes its own graph. Ordinary one-shot caches use a different identity.
- Each edit invokes the pinned rustc driver in that same process with a fresh compiler context, `-Zthreads=1` and the session's private `-Cincremental` directory. After priming, `-Zassert-incr-state=loaded` requires successful graph loading. Rustc keeps its initial graph as the baseline. The worker discards the per-edit working directory after destroying the compiler context and skips serialization of query results for that directory. An unchanged request can use the verified MIR without a compiler invocation. ZJIT starts fresh for each table.
- A [worker-local snapshot](../shim/src/leaf.rs) can prove that just one non-const, non-generic `fn(char) -> bool` body changed. It compares source files, hashes of the text on both sides of the body, HIR owner identities and fingerprints, signatures and attributes against the first compilation. The direct module's closing position and macro lint positions can move. The function must have been reachable at priming. Both the primed and current function must have only scalar locals, no promotions and no used or mentioned item edges. The snapshot stores stable definition hashes and rustc placement records for the selected graph. It never stores MIR or compiler references. The shim resolves every definition in the new context and uses the original linkage and visibility for the private encoder. This skips whole-crate partitioning and encoding disposable library metadata. Full analysis, reachable body and ABI checks, fresh MIR encoding and late diagnostics still run. Missing evidence or a wider change requires full collection, partitioning and metadata. The parent consumes the worker's completion marker separately from the MIR payload.
- The [session](../src/mir/resident.zig) pins the exact warm receipt. It rechecks tools, dependency search paths and artifacts before asking an existing worker to analyze. On an edit the runner checks the project graph while rustc works. It requires successful compiler completion, fresh matching dep-info, valid MIR and a second input check before publishing or executing the new result. The [digest memo](../src/mir/digests.zig) reuses hashes of tools and Cargo artifacts only for matching inode, size, modification and change times outside the two-second clock guard. Source and manifest bytes are read again. The resident runner checks root inputs, tools and dependency artifacts concurrently with separate digest maps. All tasks finish before the final event poll.
- The [final check](../src/mir/fence.zig) watches the project files and directories with macOS vnode notifications during the graph walk. A session can retain up to 4,096 watches, reserving at least 64 descriptors from the soft limit for other work when available. A change between requests requires fresh registrations. The runner still recomputes the graph on each request. Before accepting the overlapping graph check, it resolves the paths again, compares file identities and timestamps, rechecks missing paths and polls the queue. A change rejects the edit. Incomplete coverage requires another full graph check. Tools, the dependency search set and root sources are still verified separately after compilation.
- A session retains one previous successful MIR export for an exact undo or redo, bounded by the same 64 MiB response limit. It can reuse this export only with the same pinned recipe and a matching digest of the entire input manifest. Rustc still runs full analysis, including type and borrow checking, writes fresh dep-info and reports late diagnostics. Only the metadata and backend export steps are omitted for a match. The parent checks the compiler reply and dep-info before validating the saved MIR. Every new version requires the backend.
- A lost graph, compiler error, changed project, invalid receipt or failed response ends the active session. No prior table is substituted. The runner terminates the worker and removes its private outputs on EOF or error. The [trust requirements](#storage-and-trust) still apply.
- With `--trace`, `mir resident` reports the compiler PID, cumulative successful analyses, whether this request loaded a graph, digest hits and the duration of graph verification inside `recheck_ns`. `graph_confirmed=1` records successful vnode verification, `watches_reused=1` indicates that the prior watches were still valid and `export_reused=1` records an exact return to the previous export. `checked_leaf=1` identifies a fresh export with the metadata shortcut. It cannot accompany `export_reused=1`. `mir first_result` is the first computed scalar. The complete table follows only after the sweep. See the [rust-analyzer measurements](perf/mir-resident.md).

## Rechecking a dependency without Cargo

Use `--recheck-deps` with `--warm --recheck`, both private caches and `--native=parser::is_rust_whitespace`. This experiment covers a caller with a single direct extern, the local workspace library `parser`. Other libraries may be dependencies of `parser`. The [test](../scripts/bench_mir_deps.py) creates the [caller](../tests/mir/keep.rs) in a private copy of the [pinned checkout](#cargo-library-mode) and edits the actual parser leaf.

```sh
CARGO_BUILD_JOBS=1 mise run test-mir-deps -- --source "$RA"
```

For your own eligible workspace, set `MANIFEST` to the workspace manifest, `PACKAGE` to the caller package and `ROOT_FN` to its public `fn(char) -> bool` path. Keep the same target, caches, command and environment across restarts.

```sh
MIR=$(mktemp -d)
ABI=$(mktemp -d)
export CARGO_TARGET_DIR=$(mktemp -d)
mise run run-mir -- --warm --recheck --recheck-deps --trace --no-jit \
  --manifest-path="$MANIFEST" --package="$PACKAGE" --root="$ROOT_FN" \
  --native=parser::is_rust_whitespace --mir-cache="$MIR" --adapter-cache="$ABI" > answers.bin
```

1. Start with an empty project target so Cargo invokes the [workspace wrapper](../src/mir/checked.zig) for the dependency. A fresh Cargo artifact by itself cannot supply the original rustc invocation. Without a supported command in the index, an edit goes to Cargo. Omit `--recheck-deps` to restore this behavior for every dependency edit.
2. Change the body of a function in an existing Rust source of `parser`. Repeat only the runner command. Expect `cargo_runs=0 dep_analyses=1 rechecked=1 root_analyses=1 mir_hit=0`. The [dependency check](../src/mir/dependency.zig) runs rustc in a private directory and validates the resulting dep-info. A second rustc invocation checks the caller and exports fresh MIR against those exact metadata bytes. No caller archive or executable is linked.
3. [Binding](../src/mir/imports.zig) requires the shim to identify that metadata by path and digest. The [native loader](../src/mir/native.zig) uses the matching new archive and metadata pair, the checked transitive artifacts and a generation-specific adapter key. For a new generation expect `cache_hit=0 cache_stored=1` at `native_bound`. This step compiles and links the adapter with rustc. The linker may query the platform SDK.
4. After final input verification the runner publishes the new entries and replaces the warm index last. Repeat again without editing. Expect `warm_hit=1 cargo_runs=0 dep_analyses=0 root_analyses=0` and a checked adapter hit. A subsequent edit to the caller alone uses the new metadata even though Cargo's target still contains the original build.

Eligibility depends on the observed input set and fresh compiler checks. The runner does not attempt to classify a source diff as a body edit. The [project check](../src/mir/project.zig) keeps the original Cargo paths, dep-info and artifact digests as a baseline. It checks the newer parser source manifest separately. The [private store](../src/mir/adapter_store.zig) keeps the replacement archive and metadata together in a `.zmd` file beside the MIR. Its key includes the original invocation identity, current source checksums and both output digests. The warm index binds this generation to the caller MIR and adapter. Damage or missing evidence causes a miss. Entries from older generations can remain on disk under the same [storage and trust rules](#storage-and-trust).

Without [a selected transitive dependency](#rechecking-a-transitive-dependency-without-cargo), a change to another dependency requires Cargo. A simultaneous caller and parser edit, a workspace layout change or a configuration mismatch returns control to Cargo before direct compilation. The [recheck failure rules](#rechecking-edits-without-cargo) apply once either compiler invocation starts. A changed set of inputs, incompatible signature, unsupported ABI or failed symbol check stops dispatch. The runner never uses a previous result to hide the error.

`dep_analyses` counts only direct dependency compilations. `dep_recheck_ns` covers native compilation, dep-info validation and reading both files. `recheck_ns` covers the subsequent caller check. `warm_store_ns` includes final checks, deferred adapter publication, the dependency write and the index update. See the [rust-analyzer comparison](perf/mir-deps.md) for timing boundaries and cache sizes.

## Rechecking a transitive dependency without Cargo

For a chain from the caller to `parser` to a local library, pass `--recheck-transitive=CRATE` in addition to [the direct dependency flags](#rechecking-a-dependency-without-cargo). Use the library's Rust crate name as Cargo passes it to `--extern`. The caller must have only the parser as a direct dependency. The parser can have other dependencies. The selected library may have its own dependencies. Only the parser may consume it unless you enable [shared dependency rechecks](#rechecking-a-shared-dependency-without-cargo).

```sh
CARGO_BUILD_JOBS=1 mise run test-mir-transitive -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run test-mir-transitive -- --source "$RA" --upstream-parser
```

The [differential](../scripts/bench_mir_transitive.py) creates a temporary copy of the pinned rust-analyzer source. The upstream whitespace predicate calls only a local helper. The fixture extends the predicate with `|| stdx::char_has_case(c)` before the first build so its existing `stdx` dependency affects the answer. Only the body of `stdx::char_has_case` changes during the experiment. The second command leaves the parser untouched and requires byte-identical answers despite fresh compilation. See the [timings and full reproduction](perf/mir-transitive.md).

For another eligible workspace, use the same setup as for [a direct edit](#rechecking-a-dependency-without-cargo). Start with an empty target and fresh caches. Keep the flag and the rest of the environment identical across processes.

```sh
mise run run-mir -- --warm --recheck --recheck-deps --recheck-transitive=stdx \
  --trace --no-jit --manifest-path="$MANIFEST" --package="$PACKAGE" --root="$ROOT_FN" \
  --native=parser::is_rust_whitespace --mir-cache="$MIR" --adapter-cache="$ABI" > answers.bin
```

1. During the initial Cargo run, the [wrapper](../src/mir/checked.zig) observes all compiler commands, including registry crates. It retains the commands needed for the three requested libraries. For other libraries it reports the crate name, dep-info path and extern files. The [project check](../src/mir/project.zig) requires evidence for each library to exclude a second consumer of the edited crate. Missing commands for fresh artifacts, an unmatched selection or a shared dependency can leave only ordinary warm hits and direct parser rechecks available.
2. After an edit to an existing source of the selected dependency, the pinned compiler rebuilds that library and the parser in order. It checks the caller against the new parser metadata, exports fresh MIR and builds the ABI adapter for a new generation. The [private search directory](../src/mir/search.zig) keeps old Cargo outputs out of transitive resolution. The compiler and linker see matching replacements even when Cargo uses separate output directories.
3. The [dependency store](../src/mir/dependency.zig) records one `.zmd` archive and metadata pair per rebuilt library. The parser key includes the key of its dependency. The caller MIR and adapter refer to the parser generation. Input and symbol checks precede publication and the [index](../src/mir/warm.zig) changes last. A subsequent caller or parser edit uses the same private dependency. The Cargo target remains available as the original baseline.

| Launch | `cargo_runs` | `dep_analyses` | `root_analyses` | `warm_hit` |
| --- | ---: | ---: | ---: | ---: |
| Empty target and caches | 1 | 0 | 1 | 0 |
| Transitive edit | 0 | 2 | 1 | 0 |
| Parser edit | 0 | 1 | 1 | 0 |
| Caller edit | 0 | 0 | 1 | 0 |
| Unchanged repeat | 0 | 0 | 0 | 1 |

`transitive_recheck_ns` is the portion of `dep_recheck_ns` spent compiling and checking the selected dependency. The difference covers the parser. The caller and adapter retain their separate timers.

Only one crate may change per direct launch. More changes, incomplete evidence, a damaged pair or a graph mismatch send the request to Cargo before recompilation. After recompilation begins, a compiler error, a different input set, a concurrent mutation detected by the checks or an ABI failure stops execution. Keep inputs and private storage stable and trusted as described under [storage and trust](#storage-and-trust). Omit `--recheck-transitive` to let Cargo handle all transitive edits.

## Rechecking a shared dependency without Cargo

Add `--recheck-shared` to [the transitive command](#rechecking-a-transitive-dependency-without-cargo) from the first launch. It uses a separate warm index. Omit it to restore the single-consumer restriction. The same storage, toolchain and ABI checks apply.

The caller must have exactly one dependency, `parser`. The selected library can feed the parser directly and through independent local libraries. It can also feed two or more such libraries without a direct edge to the parser. Every intermediate consumer must be a direct dependency of the parser and cannot depend on a sibling. The single chain remains eligible.

1. On a clean Cargo build the [wrapper](../src/mir/checked.zig) also records eligible local commands. The [graph check](../src/mir/project.zig) matches dependency files and exact named `--extern` paths to Cargo artifacts. It requires evidence for all other libraries to rule out further consumers. A missing command, renamed edge on the rebuilt paths or deeper graph prevents direct replay of a shared edit.
2. When only the selected source changes, rustc builds the library once, each intermediate consumer in stable order, then the parser. [Private search paths](../src/mir/search.zig) replace the relevant metadata and archives together. The caller is checked against the new parser and the native adapter is built against the same dependencies. An edit to an intermediate consumer or to multiple crates returns to Cargo before direct compilation.
3. Each [consumer key](../src/mir/dependency.zig) includes the selected generation. The parser key includes every rebuilt library, even when its own output bytes match the baseline. The MIR and ABI caches follow that parser key. Before [updating the index](../src/mir/warm.zig), the runner verifies all inputs again. A failed direct check stops dispatch. A later caller or parser edit can reuse the complete private set.

For a parser that imports both `stdx` and a local `bridge` that also uses `stdx`, a direct edit reports `cargo_runs=0 dep_analyses=3 root_analyses=1`. Within `dep_recheck_ns`, `transitive_recheck_ns` covers stdx and `consumer_recheck_ns` covers all intermediate libraries together. The remaining time covers the parser. An unchanged repeat requires no compiler calls.

```sh
CARGO_BUILD_JOBS=1 mise run test-mir-shared -- --source "$RA"
CARGO_BUILD_JOBS=1 mise run test-mir-shared -- --source "$RA" --upstream-parser
```

The [rust-analyzer study](perf/mir-shared.md) adds the bridge dependency in a temporary archive. The first test makes both routes affect the answer. The second keeps the upstream parser source intact and checks invalidation when every answer stays the same.

## Native dependencies

Two opt-in contracts let the interpreter call native code in library mode. The caller stays in MIR. Omit `--native` to refuse external calls. `--no-jit` disables promotion of local leaves and leaves explicitly requested dependencies enabled. Neither option changes regular Cargo or strict ZJIT builds.

```sh
mise run run-mir -- --manifest-path="$RA/Cargo.toml" --package=stdx \
  --root=stdx::char_has_case --native=core-char --no-jit --trace > case.bin
mise run test-mir-native -- --source "$RA"
```

- `core-char` requires both inherent `char::is_lowercase` and `char::is_uppercase` from the compiler's core crate. The adapter uses the same pinned sysroot. rustc can inline these methods. The two measured native edges are calls to the adapter.
- `parser::is_rust_whitespace` requires the public function in a Cargo dependency named `parser`. The [test caller](../tests/mir/keep.rs) negates its result in MIR. The [harness](../scripts/bench_mir_native.py) adds that caller only to a private copy of the pinned workspace, checks the lockfile delta and selects `--package=t63-probe --root=t63_probe::keep --native=parser::is_rust_whitespace`. The checkout itself has no such package.

The shim matches reachable definitions and rejects additional imports, missing slots, generics, unsafe functions, other ABIs, hidden caller arguments and target features. It emits one private `zrust-import` line per slot alongside the existing MIR envelope. The slot and symbol index refer only to that MIR unit. For Cargo the record also carries the hex-encoded path and BLAKE3 digest of the artifact rustc used and a flag for untracked native links. The [resolver](../src/mir/imports.zig) matches its canonical path to one Cargo library artifact. The archive and any separate metadata come from the same Cargo message. The check identifies the workspace's selected dependency. Pinning rust-analyzer itself is a separate harness check.

[Preparation](../src/mir/program.zig) checks that every slot is used, that the call and target share a non-unwinding direct scalar Rust ABI, and that the argument and destination types agree with the checked layouts. A call has one `char` argument, one `bool` result and a normal successor. Boolean negation compares with zero. Integer complement remains unsupported.

The [loader](../src/mir/native.zig) then takes private copies and verifies the selected file's digest. By default it invokes the pinned rustc to compile and link a fresh [adapter](../shim/src/mir_adapter.rs) as a dynamic library with panic abort. [Reuse](#reusing-a-native-adapter) is opt-in. The parser path passes the copies explicitly to rustc. It requires a strong undefined reference to the exact compiler symbol in the adapter object and a definition in a Mach-O member of that archive. An inline-only copy fails with `MissingNativeReference`. Changed input fails with `StaleNativeArtifact`. A build or load failure stops the run before the first step. Cargo dependencies and this adapter incur native compilation and linking costs. The interpreted root has no native link.

Zig resolves only fixed C entries of type `u32 -> u32`. It validates Unicode scalars before dispatch. Rust checks the input again and calls the typed Rust function. Zig accepts only 0 and 1, stores the result and resumes the caller. The private image stays loaded across the sweep and is closed at VM exit. Only use trusted projects and toolchains. Dependencies execute with the runner's privileges and a panic can terminate the process. This mode provides no sandbox, general FFI, unwind recovery or pointer passing.

`native_bound` records the number of imports and the complete binding time. `dependency_return` reports the first completed call to each slot (0 parser, 1 lowercase, 2 uppercase). The final `dependency_calls` is the sum of the three per-slot counters. `native_calls` still counts only calls to a promoted local leaf. See the [differential and timing report](perf/mir-native.md) for the two full sweeps.

## Reusing a native adapter

Pass `--adapter-cache=DIR` together with `--native` to share verified adapter code between processes. Without this option each launch builds a fresh adapter. The runner accepts no prebuilt adapter path. Try two launches using a new private directory and the [checkout above](#cargo-library-mode).

```sh
CACHE=$(mktemp -d)
for i in 1 2; do
  mise run run-mir -- --manifest-path="$RA/Cargo.toml" --package=stdx \
    --root=stdx::char_has_case --native=core-char --no-jit --trace \
    --adapter-cache="$CACHE" > "case-$i.bin"
done
cmp case-1.bin case-2.bin
mise run test-mir-adapter -- --source "$RA"
```

The first `native_bound` should report `cache_hit=0 cache_stored=1`. The second should report `cache_hit=1 cache_stored=0` and `build_ns=0`. With only the adapter cache enabled, the runner still invokes Cargo and the compiler, rechecks the reachable graph and resumes MIR after each native call. A hit skips only compilation and linking of the adapter. The adapter cache retains no caller MIR, VM state, answers, executable mappings or ZJIT code.

### Invalidation

- Cached launches enable `-Zchecksum-freshness` and `CARGO_BUILD_FINGERPRINT=content` for the pinned Cargo. Both are necessary for a same-size source edit with a restored modification time. Build scripts still need to declare their inputs correctly. Cargo's `rerun-if-changed` checks for build scripts can still depend on modification times.
- The [key](../src/mir/adapter_key.zig) includes the selected protocol, embedded adapter, flags, target, runner and shim contents, compiler command and executable override, compiler-reported sysroot, library path and cfg, and relevant environment values. It uses the [object cache's file stamps](../src/object_cache.zig) for installed compiler and target libraries, developer tools and SDK settings. A stamp covers the path, inode, size, modification time and change time. Recent files also contribute their contents. Keep the installation stable while running.
- The parser contract additionally includes the exact symbol and the contents and paths of the direct archive and metadata. The [loader](../src/mir/native.zig) snapshots all other Cargo-reported Rust libraries and their metadata in deterministic order. It hashes their bytes and uses only those copies for dependency lookup. This conservative set can invalidate unrelated libraries. An edit confined to the interpreted caller can reuse the adapter. The core contract has no Cargo archive inputs.
- The parser's dependencies, proc-macro dylibs included, are copied into a private snapshot that the cache key covers.
- The parser cache refuses untracked native links, including build-script library or search directives and external Rust link declarations outside the supported Darwin system libraries. The loader checks dynamic library load commands before mapping the image. Omit `--adapter-cache` to use the uncached path.

### Storage and trust

Use a dedicated local directory under a trusted parent. The [store](../src/mir/adapter_store.zig) requires an owner-only directory (0700) and regular, singly linked files owned by that user (0600). The final directory component may not be a symlink. Each `.zma` file contains the object and dylib together. A bounded header and BLAKE3 digest cover the key, version, lengths and both payloads. Each payload is limited to 64 MiB. Corrupt, misplaced or incomplete entries miss. A new entry is atomically published only after symbol checks, loading and entry resolution succeed. If publishing fails, the runner prints `adapter cache not updated` and keeps the launch's result; the next launch rebuilds. Racing processes can build twice. Each compiles in its own temporary directory.

On a hit the runner materializes verified bytes under a unique private path, rechecks the parser reference against the current archive and resolves the C entries again. It never loads the mutable cache pathname. The digest detects corruption. It cannot authenticate a writer with access to the same account. Trust the cache producers, toolchain, SDK, dependencies and build scripts. This local store has no eviction policy. To reclaim space, remove its dedicated directory when no runner is using it.

`cache_lookup_ns` includes key construction, checking the entry and materializing a hit. `build_ns` times the adapter compiler and linker. `cache_store_ns` measures publication. `bind_ns` includes these stages plus artifact resolution, snapshot checks, symbol validation, loading and cleanup. For [direct dependency edits](#rechecking-a-dependency-without-cargo), the final adapter write happens after binding. That write contributes to both `cache_store_ns` and `warm_store_ns`. See the [reuse and edit measurements](perf/mir-adapter.md).

## Frontend and interpreter

On a fresh analysis [the host tool](../src/mir_main.zig) starts the pinned rustc with the installed shim and waits for a successful exit. [The shim](../shim/src/backend.rs) takes a private branch only when both `ZRUST_ZRMIR_ONLY` and `ZRUST_RUN_MIR` are set. This enters rustc's backend callback after analysis. The callback exports data and returns an empty module list. The existing dump guard skips linking. For the selected root the runner points both the object generator and linker at `/dev/null`.

[The encoder](../shim/src/encode.rs) uses `collect_and_partition_mono_items`, local `MonoItem::Fn` instances and the same `Instance::body()`, ABI and layout queries as normal builds. A generic call refers to a concrete instance. rustc's `process_exit` diagnostic item identifies the exit boundary even with shadowing or renaming. The pinned sysroot supplies compiler metadata. Generic std startup bodies and the allocator shim are omitted. External code runs only through explicit native imports. A private stdout envelope carries export duration, the optional exit symbol index and one binary [ZRMIR](ZRMIR.md) unit. In library mode the symbol index identifies the requested root. Cargo relays compiler stdout as text, so the shim hex-encodes the envelope in a single tagged line. Missing or malformed output fails the run. The stream comes from the compiler or from a [verified MIR cache hit](#reusing-checked-mir). The CLI accepts no saved MIR or machine-code file.

Directly walking decoded ZRMIR would avoid a second representation. It would still require a full supported-operation check before the first side effect, and would revisit hex constants, places and symbol references in the loop. [Preparation](../src/mir/program.zig) instead resolves them once during that check. It keeps the original MIR for promotion. This adds a measured preparation cost and avoids lowering every cold function to register IR. The pinned [ZJIT reference interpreter](https://github.com/pyrlyn/zjit/blob/bb4c7bb90755d8167e7281e4f34a9f789683aaf2/src/core/ir.zig) dispatches calls to real pointers, which would require another call mechanism here. No rustc-specific representation becomes a public API.

## Promotion

[The VM](../src/mir/vm.zig) counts entries per concrete function. Each session gets one attempt on return from the threshold call (default 32, positive integer). Single-file mode selects the first non-entry frame to reach that point. In library mode the first hot leaf with the checked predicate signature is eligible, including a leaf root. Entry counts and the mapping persist across the sweep. The active frame finishes interpreted. There is no recursion transfer, background work or on-stack replacement. The interpreter continues on refusal, emits a reason on stderr and does not keep trying.

[The bridge](../src/mir/promote.zig) accepts a self-contained, non-unwinding, non-variadic `extern "C" fn(i32) -> i32` with direct signed 32-bit argument and return layouts. This is a local function with a known invocation ABI. In single-file mode Rust-ABI functions remain interpreted. Calls inside the leaf, special alignment, sections and target features are excluded. The bridge reuses [body.lower](../src/codegen/zjit/body.zig), verifies the register IR and runs the pinned AArch64 compiler. It writes no object. [JitRuntime.add](https://github.com/pyrlyn/zjit/blob/bb4c7bb90755d8167e7281e4f34a9f789683aaf2/src/core/jit_runtime.zig) rejects unresolved relocations and handles Darwin MAP_JIT, thread write protection and instruction cache invalidation. The returned mapping outlives every dispatch and is released at VM exit. No LLVM or ORC fallback exists in the runner.

For a library leaf the bridge checks the Rust calling convention, direct scalar layouts, validity ranges and local types of `char` and `bool`. It lowers the same body with a private C entry and verifies ZJIT produced exactly one full-width integer argument and one full-width integer result, without hidden arguments. The VM calls that generated entry as `i64 -> i64`. It validates the Unicode scalar before each native call and the complete returned register before narrowing to 0 or 1. No native Rust function pointer is cast to C.

Trace timestamps are monotonic nanoseconds from inside the runner. `frontend_done` includes any compiler process and any Cargo work. It reports the nested export duration. `prepared` follows validation and lowering. `first_step` records the first executed assignment or terminator dispatch. `jit_attempt` and `jit_done` bound the synchronous attempt. `steady` follows scratch disposal and marks the same threshold in interpreter-only runs. `native_return` records the first returned native value and input. `result` counts completed calls. Single-file runs report host peak memory in `mir_memory`. Library runs report runner and child peaks in `result`.

## Verification

```sh
mise run test-mir
mise run check-mir-backend -- --summary all
mise run test-zrmir
mise run test-zjit-coverage
mise run test-backend-audit
mise run build
mise run bench-mir -- --out target/my-mir-run --rounds 8
```

`--out` names a new directory under an existing parent only you can write to (`target/` above).
Like `bench-cargo`, the MIR benchmarks reject `..`, an existing directory and a parent others can write to.
For the rust-analyzer benchmarks, omit `--out` to skip writing results. An empty value stops the command before workspace preparation.

[End-to-end tests](../scripts/test_mir.py) compare stock Rust, interpreted and tiered results. They check a nested exit, shadowing, generic instances, overflow in both directions, a cold function, a refused ABI, the last-call compilation case and a high threshold. An ad hoc hardened copy of the runner without a JIT entitlement exercises the actual ZJIT mapping refusal. It must finish the edge case with status 57 and no native calls. The compiler observer checks both disabled executable paths, backend audit silence and an empty output directory. See the [measurement report](perf/mir-run.md) for the preparation and execution boundaries.
