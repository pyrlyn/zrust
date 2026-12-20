---
title: "T60: work inside the recompiled crate after a body edit"
tags:
  - zrust
  - research
---

# T60: work inside the recompiled crate after a body edit

The question: after an edit of an ordinary function body, rust-analyzer's library `rust_analyzer` is compiled again
(253 of its 256 codegen units come from the incremental cache, 3 are compiled), and then its program (132 of 132
reused). What does that one compilation of the library do that it has done before, reads twice, or writes for
nothing?

The answer: no duplicated work that this task could remove was found where it may change things.

- The largest part of the library's compilation is rustc's own work:
  - item collection: 23%;
  - macro expansion: 12%;
  - the dependency graph and query cache: 10%.
- The shim's own repeated work comes to about 0.42 s of the 1.57 s compiler thread:
  - links and opens of the 256 objects;
  - re-reading upstream generic lists;
  - encoding.
- All of the shim's share is in `shim/src/backend.rs` and `shim/src/early_metadata.rs`. Another agent's open pull
  requests change both files, so this task left them alone.

One hypothesis was tested in a scratch copy:

- **The idea.** Skip the removal and new link of a reused object when the output already is that file.
- **The result.** Nothing changes. rustc gives every compilation's objects a new suffix (see [Object files of a crate's earlier compilations](../2026-12-stale-objects.md)),
  so the output is never the same file.
- **The measurements.** Over 12 alternated rebuilds, the library's `codegen_crate` moved by +2 ms. The timed reuse
  loop took 90.7 ms against 92.5 ms. The hypothesis is dropped, and nothing is proposed.

## Method

| | |
| --- | --- |
| Machine | Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1; an endpoint security system extension (antivirus) is active |
| Toolchain | rustc nightly-2026-11-24 (1.102.0-nightly 20fe935d5), Zig 0.17.1 |
| Base | `zig build` of `main` at `caa205c` (shim SHA-1 `a3d0cf03`) |
| Candidate | the base with the scratch shim below (shim SHA-1 `01f23952`) |
| Workload | `bench_lsp.py`'s rust-analyzer at `ab4c80c`, strict debug (`zjit-debug`), its body edit of `crates/rust-analyzer/src/version.rs` |

Every rebuild was checked: the built server's `--version` had to show the edit's marker.

The runs were started only after the other agent's builds had stayed away for 45 s and most processors were idle. The
gate was `wait_quiet` of T59's `scripts/bench_slots.py`, on its own branch.

- **Profile.**
  - A cold build, then body edits with `-Ztime-passes` for `rust_analyzer` alone.
  - `sample <rustc pid> 60 1` of the library's rustc, from its exec onwards. One sample is one millisecond.
  - Passes: four unsampled edits. Areas: five sampled edits, grouped by
    [`scripts/sample_areas.py`](../../../scripts/sample_areas.py).
- **Comparison.** [`scripts/bench_rebuild.py`](../../../scripts/bench_rebuild.py):
  - a target of its own for each install, both built cold;
  - then 12 rounds of one body edit each, the order alternating every round;
  - command: `python3 scripts/bench_rebuild.py --checkout <ra> --variant base=<prefix> --variant same=<prefix> --out <dir> --rounds 12`;
  - it writes the rows and their summary; the summary of rows written before is
    `python3 scripts/bench_rebuild.py --summarize <rows.csv>`.

## Where the library's compilation spends its time

Passes of the library's rustc over four body edits, as a median [min..max] in seconds
([passes.csv](passes.csv)):

| Pass | `rust_analyzer` library | its program |
| --- | --- | --- |
| total | 1.741 [1.672..1.846] | 0.426 [0.415..0.437] |
| `codegen_crate` | 0.648 [0.614..0.688] | 0.147 |
| `expand_crate` | 0.281 [0.275..0.307] | 0.071 |
| `monomorphization_collector_graph_walk` | 0.209 [0.206..0.247] | 0.091 |
| `link` | 0.137 [0.092..0.153] | 0.110 |
| `serialize_dep_graph` | 0.132 [0.103..0.140] | |
| `incr_comp_persist_result_cache` | 0.122 [0.090..0.133] | |
| `partition_and_assert_distinct_symbols` | 0.113 [0.104..0.124] | |
| `finish_ongoing_codegen` | 0.088 [0.083..0.099] | 0.045 |
| `generate_crate_metadata` | 0.079 [0.073..0.079] | |

The builds took 2.67 to 2.98 s. `zrust-codegen` compiles the 3 units in about 20 ms.

The library's compiler thread by area, five sampled body edits ([samples.csv](samples.csv)). An area inside another
one is counted in both: the generic lists are part of the collection.

| Area | Code | ms per rebuild | Share |
| --- | --- | --- | --- |
| item collection and partitioning | rustc | 358.8 | 22.8% |
| macro expansion | rustc and the proc macros | 187.4 | 11.9% |
| dependency graph and query cache | rustc | 156.0 | 9.9% |
| rlib archive: open and write every object | rustc, from shim `backend.rs` `link` | 121.0 | 7.7% |
| work products: link of each object into the new session | rustc, from shim `backend.rs` `save_work_products` | 79.6 | 5.1% |
| crate metadata | rustc | 75.2 | 4.8% |
| reuse_object: link of each unchanged object | shim `backend.rs` | 74.4 | 4.7% |
| upstream generic lists: open and decode | shim `early_metadata.rs` | 73.2 | 4.7% |
| encoding of the compiled units | shim `encode.rs` | 36.0 | 2.3% |
| local generic list: write | shim `early_metadata.rs` | 33.4 | 2.1% |
| compiler thread in all | | 1571.2 | 100% |

The files take more of the time than they would on most machines. Measured with Python's `os.link`, `os.unlink`,
`os.open` and `os.stat` on 256 files of 40 kB, at several moments of the session:

| Operation | Time per file |
| --- | --- |
| hard link | 257–395 µs |
| removal and hard link | 319–416 µs |
| first open of a file just written | 540–1850 µs |
| open again | 47–100 µs |
| `stat` of two files | 6–9 µs |
| removal | 56 µs |

The endpoint security extension checks file operations, which explains the slow links and the slow first opens.

Every rebuild does four things to each of the 256 objects:

1. links the cached object under the compilation's new name (`reuse_object`);
2. links the object into the new session directory (`save_work_products`);
3. opens it for the archive;
4. later removes the name of the compilation before (`stale_objects.rs`, cheap here).

Its program does the same for its 132 objects.

## The hypothesis tested, and why it failed

`reuse_object` calls `rustc_fs_util::link_or_copy`, which removes the destination and then links the cached object to
it. The hypothesis was that the destination is usually the very file in the cache already, left by the previous build,
so both operations could be skipped when the two paths name one file.

The patch, applied to a scratch copy of the shim and never to the repository:

```rust
    let source = old_directory.join(saved);
    if same_file(&source, object) {
        return Ok(());
    }
    rustc_fs_util::link_or_copy(&source, object)...

#[cfg(unix)]
fn same_file(a: &Path, b: &Path) -> bool {
    use std::os::unix::fs::MetadataExt;
    match (std::fs::metadata(a), std::fs::metadata(b)) {
        (Ok(a), Ok(b)) => a.dev() == b.dev() && a.ino() == b.ino(),
        _ => false,
    }
}
```

Twelve alternated body edits, each install in its own target ([rows](ab-same-file.csv), and
[their summary](ab-same-summary.csv) from `--summarize`, with the passes left out here). Medians [min..max] in seconds.
"Paired" is the median over the rounds of candidate minus base.

| Measure | base | candidate | paired | candidate faster |
| --- | --- | --- | --- | --- |
| build | 2.158 [2.097..3.042] | 2.154 [2.060..2.253] | −0.037 | 9 of 12 |
| library rustc total | 1.365 [1.345..2.027] | 1.359 [1.311..1.430] | −0.037 | 8 of 12 |
| library `codegen_crate` | 0.434 [0.418..0.483] | 0.433 [0.415..0.507] | +0.002 | 5 of 12 |
| library `link` | 0.101 [0.083..0.431] | 0.089 [0.076..0.119] | −0.018 | 9 of 12 |
| program rustc total | 0.395 [0.352..0.422] | 0.398 [0.375..0.418] | +0.000 | 6 of 12 |

The machine was quieter than during the profile, so the base is faster than in the tables above.

The skip lives in `codegen_crate`, and `codegen_crate` did not move. The other differences are in passes the patch
does not touch. A second pair of scratch shims timed the reuse loop itself over six edits each
([reuse-loop.csv](reuse-loop.csv)):

| | library, 253 units | program, 132 units |
| --- | --- | --- |
| base | 92.5 ms [82.6..95.3] | 45.1 ms [40.8..51.9] |
| candidate | 90.7 ms [85.4..96.0] | 45.3 ms [42.9..52.6] |

The candidate also logged each miss of the skip. It never hit:

- the cached object is `…/incremental/rust_analyzer-28vw4vmuyk37b/s-…/01hnq5a9u5eketqkf18zi0b6p.o`;
- the output is `…/out/rust_analyzer-4548aab7fb7f2db9.01hnq5a9u5eketqkf18zi0b6p.1xys32n.rcgu.o`;
- the next compilation names it `….1f3aq5b.rcgu.o`.

Under `-C incremental` rustc draws a suffix for each compilation, and a reused unit is a hard link under the new name
([Object files of a crate's earlier compilations](../2026-12-stale-objects.md) recorded this before). There is never an earlier file at the destination, so removing
nothing and linking once is all `link_or_copy` does.

The 90 ms is the cost of the one hard link per reused unit, on this machine.

## What is left, for whoever changes these files

These are unverified ideas, not measured changes:

- **About 0.3 s of file operations.** The reused objects' links, the work products' links and the first opens of
  freshly linked files cost about 0.3 s per body edit on this machine:
  - library: 74 + 80 + 121 ms;
  - program: about 45 ms of links.
  - On a machine without such software, a tenth of that.
- **Fewer links.** The links could go if rustc were handed each reused unit's object where the new session keeps it,
  not under a new name in the output directory. [Object files of a crate's earlier compilations](../2026-12-stale-objects.md) found that the debug map names the
  `.rlib`'s members, not the files beside it.
  - What has to be checked: `link_binary` removes module objects that it does not keep for their debug information,
    and the session's own file must not be among them.
- **The upstream generic lists.** These lists are read and decoded again in every compilation, 73 ms of the library's.
  The dependency graph never takes them as unchanged. Keeping them between compilations is a cross-build cache: out
  of this task's rules.

## Edits that must still build and behave

[`tests/support/edit-kinds.sh`](../../../tests/support/edit-kinds.sh) builds a library and a program that uses it, in
one strict debug Cargo target. It then rebuilds after each of these edits:

- a body;
- a new public function;
- the body of a generic function the program instantiates;
- an `#[inline]` body;
- a constant;
- a macro;
- every edit taken back.

After each build, the program must print what the source says, and no unit may go to LLVM. After the body edit, the
library must reuse a unit. Both the base and the candidate passed (`edit kinds ok`).

The script is not wired into `build.zig`, which another agent's open pull requests change. Run it as:

`sh tests/support/edit-kinds.sh zig-out/bin/zrust`

## Not another agent's work

At the time of writing, the open pull requests of the other agent were #117, #125, #127 and #129 to #134. Between
them they change:

- `shim/src/backend.rs`, `encode.rs`, `early_metadata.rs`, `interface_hash.rs` and `lib.rs`;
- `src/codegen_main.zig`, `src/jit*`, `src/cargo*.zig`, `src/main.zig` and `src/incremental.zig`;
- `build.zig`, `docs/Home.md` and their own notes.

This task changes none of those:

- `plan/T60/`;
- this note and its data;
- `scripts/bench_rebuild.py`, `scripts/sample_areas.py` and `scripts/test_bench_rebuild.py`;
- `tests/support/edit-kinds.sh`;
- one link in [Rebuilds after an edit](../2026-12-incremental-rebuilds.md).

Dependent-crate reuse (#117, T58) is about which crates compile. This task looked only inside the one that does.
