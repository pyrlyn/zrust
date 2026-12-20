---
title: "Rebuilds after an edit: units reused under -C incremental"
tags:
  - zrust
  - research
---

# Rebuilds after an edit: units reused under `-C incremental`

Measurements for T22.8. Under `-C incremental` the shim reused no codegen unit after any edit that changed how the
crate is split into units, and compiled the whole crate again. This note records which edits those are, what the fix
changes on tokio, and where the rest of a rebuild's time goes.

## Summary

- A unit's task reads rustc's `codegen_unit` query, which rustc cannot run again from its dependency node (the key is
  the unit's name). When the partitioning had changed anywhere, rustc therefore counted every unit as changed. The shim
  now asks for `codegen_unit` of every unit before it asks which units to reuse, as rustc's own backends do.
- After a one-line edit of a function body in tokio, the library reuses 226 of its 256 units instead of none. Its
  rebuild goes from 1.50 s to 1.10 s (stock rustc: 1.04 s), and the library with one integration test from 1.79 s to
  1.32 s (stock rustc: 1.25 s).
- Inside rustc, `codegen_crate` of that rebuild falls from 0.53 s to 0.20 s. The 0.95 s around it is the same with or
  without the fix: macro expansion, metadata, writing the incremental session, the archive.

## Method

Machine: Apple M3 Max, 16 cores, 64 GB, macOS 27.0, with other work running (load average 14 to 18 during the library
measurements, 42 to 55 during the build of all targets), so CPU times are steadier than wall times. rustc
1.102.0-nightly (`nightly-2026-11-24`), Cargo 1.100.0, zrust `main` at `3493e6f` against the same commit with the fix,
both built with `zig build -Doptimize=ReleaseFast`. tokio at `0dfdc6ac`, Cargo's `dev` profile, incremental on.

The edit is one line in `tokio/src/sync/batch_semaphore.rs`:
`self.permits.load(Acquire) >> Self::PERMIT_SHIFT` becomes
`std::hint::black_box(self.permits.load(Acquire)) >> Self::PERMIT_SHIFT`, and back on the next repeat. Each build has a
target directory of its own per scenario, built once before the measurements; per repeat the line is toggled once and
every build rebuilds from it, in an order that alternates between repeats. Wall time is Cargo's, from start to exit.

| Scenario | Command | rustc runs after the edit |
| --- | --- | --- |
| library | `cargo build -p tokio --features full` | 1 |
| library and one test | `cargo test -p tokio --features full --test sync_mutex --no-run` | 4 |
| all test targets | `cargo test -p tokio --features full --lib --tests --no-run` | 193 |

## Which edits lost every unit

A library of three modules and ten units, compiled twice in one incremental directory with the edit in between; the
figures are the units reused by the second compilation.

| Edit | `main` | Fix | Stock rustc |
| --- | --- | --- | --- |
| A constant in a function body | 9 of 10 | 9 of 10 | 9 of 10 |
| A comment line above a module (the lines below move) | 8 of 10 | 8 of 10 | 8 of 10 |
| A function gains a call to an instance the crate already has | 0 of 10 | 9 of 10 | 9 of 10 |
| A function gains a call to a new instance | 0 of 10 | 8 of 10 | not measured |
| A function gains a call to a generic function of the crate | 0 of 11 | 9 of 11 | not measured |
| A function is added | 0 of 10 | 8 of 10 | 8 of 10 |

The edits that kept their units on `main` are those that leave the result of `collect_and_partition_mono_items` as it
was: the same items in the same units with the same size estimates.

## tokio after the body edit

Median of 7 repeats for the first two scenarios, of 3 for the third.

| Scenario | Build | Wall, s | CPU, s | tokio library's rustc, s | Units reused |
| --- | --- | --- | --- | --- | --- |
| library | `main` | 1.50 | 1.59 | 1.43 | 0 of 256 |
| library | fix | 1.10 | 0.99 | 1.01 | 226 of 256 |
| library | stock rustc | 1.04 | 1.28 | 0.94 | |
| library and one test | `main` | 1.79 | 2.28 | 1.40 | 153 of 410 |
| library and one test | fix | 1.32 | 1.64 | 0.96 | 384 of 410 |
| library and one test | stock rustc | 1.25 | 2.17 | 0.93 | |
| all test targets | `main` | 11.40 | 66.7 | | 10,425 of 11,084 |
| all test targets | fix | 10.55 | 65.7 | | 10,909 of 11,084 |
| all test targets | stock rustc | 9.76 | 62.6 | | |

In the build of all targets the two crates the edit is in (the library and its unit tests) reuse 231 and 253 of their
256 units instead of none. The rest of that build is the 191 crates that depend on the library and are compiled again
whatever the edit; its wall times ranged from 7.5 s to 13.3 s under the load of the machine, so only the CPU time says
anything there.

## Passes of the library's rebuild

The tokio library's rustc command of the "library and one test" scenario, run by hand with `-Ztime-passes` after each
toggle of the edit; median of 5, seconds. Passes under 0.03 s are left out.

| Pass | `main` | Fix |
| --- | --- | --- |
| `expand_crate` | 0.210 | 0.199 |
| `resolve_crate` | 0.065 | 0.062 |
| `type_check_crate` | 0.044 | 0.042 |
| `generate_crate_metadata` | 0.136 | 0.132 |
| `codegen_crate` | 0.533 | 0.201 |
| `finish_ongoing_codegen` | 0.119 | 0.139 |
| `incr_comp_serialize_result_cache` | 0.032 | 0.031 |
| `serialize_dep_graph` | 0.041 | 0.047 |
| `link` | 0.140 | 0.135 |
| total | 1.489 | 1.156 |

`codegen_crate` holds the collection and partitioning of the crate's items as well as the shim's encoding, and
`finish_ongoing_codegen` is the wait for `zrust-codegen`. What is left after the fix is mostly not code generation:
stock rustc needs 0.94 s for the same crate.

[T60: work inside the recompiled crate after a body edit](t60/results.md) looks inside the same kind of rebuild on
rust-analyzer's library.
