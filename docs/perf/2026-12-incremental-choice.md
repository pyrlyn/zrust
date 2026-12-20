---
title: "Which crates are compiled incrementally"
tags:
  - zrust
  - research
---

# Which crates are compiled incrementally

Measurements for T22.9. Cargo passes `-C incremental` to every crate of a workspace. This note records which crates of
the tokio test build gain from rustc's incremental data, the rule the driver chooses by, and what the choice changes.

## Summary

- The tokio test build is 194 compilations with `-C incremental`. Their incremental data is 975 MiB of an 1,843 MiB
  target directory. Nine of them are faster to rebuild with it; for the rest it changes nothing that can be measured.
- The driver now passes `-C incremental` on only for a crate whose recorded size is at least `min_size`
  (`src/incremental.zig`, 75,000). A crate that has no recorded size yet is compiled without it.
- On tokio: a clean build of all test targets takes 13.2 s instead of 17.0 s and leaves a target directory of
  1,090 MiB instead of 1,843 MiB. After rebuilds the directory is 1,510 MiB instead of 1,837 MiB (incremental data
  406 MiB instead of 963 MiB). Rebuilds after an edit take the same time as with incremental data for every crate.
- The price: the first rebuild of a large crate after a clean build has no incremental data to start from. For the
  tokio library that one rebuild takes 2.5 s instead of 1.3 s.

## Method

- tokio at `0dfdc6ac`, `dev` profile, features `full`, Cargo 1.100.0, rustc nightly-2026-11-24, `CARGO_INCREMENTAL=1`,
  an Apple M3 Max. The machine was in use by other work throughout: load averages between 12 and 60. Wall times are
  to be compared within a table, not across tables or with other notes; CPU time is the steadier figure.
- One build of zrust, with `ZRUST_INCREMENTAL` set to `always` (every crate, as before this change), `auto` (the
  choice) and `never` (no crate); and the same nightly's rustc with its own backend (`stock`). The build is this
  change on top of T22.8 (units reused after an edit that changes how a crate is split into units): the rebuild
  times and the counts of reused units depend on that fix, the sizes and the clean build do not.
- Clean build: `cargo test -p tokio --features full --lib --tests --no-run` into an empty target directory.
- Rebuilds: the body of one function of the library (`tokio/src/sync/batch_semaphore.rs`) is changed, and Cargo
  builds the library (`cargo build -p tokio --features full`), the library and one test
  (`cargo test … --test sync_mutex --no-run`), or all test targets. Each variant has its own target directory per
  scenario, built in full first. The first rebuild after that build is reported on its own ("first rebuild").
- The variants run in an order that alternates between repeats. The figures are medians: of 3 for the clean build
  and the rebuild of all targets, of 9 for the other two rebuilds.
- A crate's own rebuild: a test function is appended to the test's file and a constant in it changed per repeat;
  `cargo test … --test <name> --no-run`, median of 5, `always` against `never`.

## What a crate gains

`generated` is the sum of rustc's size estimates of the crate's codegen units; `bodies` is the number of bodies
(functions, closures, constants) the crate itself has; `size` is `generated + 100 × bodies`, the number the shim
records. `data` is the crate's incremental data after a clean build. The times are the crate's rebuild after an edit
of its own file, with and without `-C incremental`.

| Crate | generated | bodies | size | data, MiB | with, s | without, s |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| tokio, unit tests | 169,970 | 7,524 | 922,370 | 100.9 | 2.66 † | 4.56 † |
| tokio, library | 86,725 | 5,030 | 589,725 | 78.6 | 1.11 † | 1.91 † |
| rt_common | 493,950 | 911 | 585,050 | 123.9 | 0.80 | 2.59 |
| task_local_set | 102,668 | 295 | 132,168 | 28.2 | 0.53 | 0.81 |
| async_send_sync | 23 | 1,254 | 125,423 | 6.6 | 0.58 † | 0.86 † |
| rt_threaded | 104,984 | 171 | 122,084 | 28.5 | 0.55 | 0.79 |
| sync_mpsc | 70,056 | 434 | 113,456 | 20.0 | 0.52 | 0.76 |
| task_join_set | 74,923 | 154 | 90,323 | 20.7 | 0.49 | 0.62 |
| macros_select | 28,423 | 583 | 86,723 | 13.3 | 0.60 | 1.11 |
| *`min_size`: 75,000* | | | | | | |
| rt_handle_block_on | 37,490 | 241 | 61,590 | 12.3 | 0.48 | 0.49 |
| task_id | 47,590 | 103 | 57,890 | 13.6 | 0.43 | 0.49 |
| rt_basic | 42,111 | 77 | 49,811 | 11.8 | 0.40 | 0.49 |
| io_async_fd | 26,966 | 186 | 45,566 | 10.4 | 0.51 | 0.47 |
| sync_rwlock | 21,183 | 92 | 30,383 | 7.3 | 0.41 | 0.39 |
| time_pause | 15,729 | 89 | 24,629 | 5.9 | 0.43 | 0.38 |
| fs_file | 13,642 | 90 | 22,642 | 5.5 | 0.47 | 0.40 |
| sync_mutex | 5,476 | 40 | 9,476 | 2.8 | 0.36 | 0.32 |

† The crate's compilation after the edit of the library, from the rebuild of all targets (the library: from its own
rebuild). These crates have no edit of their own in the measurements.

The other 177 compilations are smaller than `rt_handle_block_on`; the median size is 6,848.

### Why two terms

rustc's size estimate counts the code that is generated for a crate: roughly, MIR statements after
monomorphisation. It follows the cost of a test crate well, because most of a test's cost is code instantiated from
the library. It is wrong for a crate whose cost is in the frontend:

- The library's estimate (86,725) is below that of `task_local_set` (102,668), and incremental data saves the
  library 0.8 s and `task_local_set` 0.3 s. The library has 5,030 bodies to type check and borrow check; the test
  has 295.
- `macros_select` has an estimate of 28,423, in the range where incremental data saves nothing, and it saves 0.5 s.
- `async_send_sync` generates no code at all (23) and takes 0.6 s to compile.

The number of bodies alone is no better: `rt_common` (911 bodies) gains the most of any test.

With 100 per body the nine crates that gain are above 86,000 and every measured crate that does not is below 62,000.
`min_size` is between the two. Both numbers come from this one build; a project with crates of another shape may
want another weight, and `ZRUST_INCREMENTAL=always` is there for it.

### What the threshold keeps

| `min_size` | crates compiled incrementally | data kept, MiB | data not written, MiB |
| ---: | ---: | ---: | ---: |
| 40,000 | 20 | 537 | 439 |
| 50,000 | 12 | 458 | 517 |
| 60,000 | 10 | 433 | 542 |
| **75,000** | **9** | **421** | **555** |
| 100,000 | 7 | 387 | 589 |
| 150,000 | 3 | 303 | 672 |

## Results

Clean build of all test targets (median of 3):

| | wall, s | CPU, s | target, MiB | incremental data, MiB |
| --- | ---: | ---: | ---: | ---: |
| `always` | 16.97 | 118.55 | 1,843 | 977 |
| `auto` | 13.18 | 102.36 | 1,090 | 1 |
| `never` | 14.11 | 105.62 | 1,089 | 0 |
| stock | 19.37 | 157.45 | 2,205 | 1,427 |

Rebuild after the edit of the library:

| Scenario | | wall, s | CPU, s | first rebuild, s | units reused | target, MiB | incremental data, MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| library | `always` | 1.23 | 1.05 | 1.31 | 226 of 256 | 148 | 81 |
| | `auto` | 1.18 | 1.05 | 2.45 | 226 of 256 | 152 | 77 |
| | `never` | 1.99 | 3.17 | 2.00 | 0 of 16 | 78 | 0 |
| | stock | 1.07 | 1.27 | 2.76 | | 199 | 95 |
| library and one test | `always` | 1.46 | 1.72 | 1.42 | 384 of 410 | 293 | 94 |
| | `auto` | 1.43 | 1.87 | 2.80 | 231 of 261 | 286 | 77 |
| | `never` | 2.33 | 3.92 | 2.29 | 0 of 21 | 212 | 0 |
| | stock | 1.40 | 2.05 | 1.38 | | 349 | 112 |
| all test targets | `always` | 10.13 | 66.25 | 13.42 | 10,909 of 11,084 | 1,837 | 963 |
| | `auto` | 9.40 | 64.96 | 11.99 | 1,322 of 1,870 | 1,510 | 406 |
| | `never` | 11.50 | 76.20 | 11.85 | 0 of 631 | 1,091 | 0 |
| | stock | 11.31 | 61.50 | 9.99 | | 2,202 | 1,409 |

The rebuild of all targets was measured under the heaviest load (26 to 60) and its three wall times spread by
several seconds in every variant (`always`: 8.8, 14.0, 10.1; `auto`: 9.1, 10.9, 9.4); its CPU times are within 3 s.
Stock's first rebuild of the library (2.76 s) is one sample taken while the load changed, not a property of stock.

In `auto` under the last scenario nine of the 193 crates were compiled incrementally: the nine above the line in the
table of crates.

## Limits

- **The first rebuild after a clean build.** A crate's size is known only after it has been compiled once, and that
  compilation is without `-C incremental`. So the next compilation of a large crate starts incremental data from
  nothing: it costs what a compilation without it costs, and a little more for writing the data (library: 2.45 s
  against 2.00 s). Every rebuild after that one is incremental. Compiling an unknown crate incrementally instead
  would write all 977 MiB in the clean build and take its 3.8 s, to save that one rebuild for nine crates.
- **A crate near the threshold** can cross it as it is edited. Crossing upwards costs one rebuild as above; crossing
  downwards leaves its incremental data in the target directory, unused, until `cargo clean`.
- **Data already there.** A target directory built before this change keeps the incremental data of its small
  crates until `cargo clean`: the driver does not delete what rustc wrote.
- **Where the driver does not choose.** A compilation without `--crate-name`, one whose arguments are in a response
  file, and one that generates no code (`cargo check`) keeps what the command line says.
- **The target directory is still far from small.** Without any incremental data the tokio test build is
  1,089 MiB: the test executables and their debug information, which this change does not touch (T22.7 measures
  them).
