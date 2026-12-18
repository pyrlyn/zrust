---
title: "Live target size for native Tokio tests"
tags:
  - zrust
  - research
---

# Live target size for native Tokio tests

The requested 200,000,000 bytes remain out of reach with the current
incremental sessions. This is a storage improvement for the existing
native runner. The test library, unit tests and integration test binaries
retain the same source selection. No graph, query cache, work product
or debug information was packed, moved out of the tree or pruned.

## Measurement

Apple M3 Max, 16 cores, 64 GiB, macOS 27.0.1. Zig 0.17.1 and
nightly-2026-11-24. ZRust base `933c3dfe44a8726fbd3a0a36404757649530d2c8`,
candidate `5bcce96519a2df4b961a9985cfbda7cc2d64bfc8`.
Both pinned ZJIT to `d8e68183d2b519135755ca627d7714720d06342e`.
Tokio `0dfdc6ac20029a0c0271626379504318d4f1c7f2` with lock file SHA-256
`4293ba00e3ec5983a9fe8b93c332ed383e60013e0acb03dc35a156cb84aad5fc` and
the T24 crate-type change. A private offline Cargo home held identical
dependencies. See the [commands](../../SMALL_TARGET.md). The control uses
the shared libtest recipe, including its preparation in the cold build.
The candidate uses the compact flag without that dylib. Both use the
low-level RUSTC entry point, legacy mangling, dynamic std and Tokio,
four Cargo jobs, CARGO_INCREMENTAL=1 and the default automatic policy.
The native Cargo command defaults to a different incremental policy.

Three fresh target pairs, alternating which configuration ran first.
The edit adds `.wrapping_add(0)` to the return expression of
`available_permits` in tokio/src/sync/batch_semaphore.rs. Revert restores
the original bytes. The first four rows per target use the full test
selection. Then repeat the edit for the library alone, the sync_mutex
integration test alone and all test targets, reverting and rebuilding
the full set after each. The library-only configuration adds artifacts.
All test builds use `--no-run`. The functional checks run separately.

[Raw rows](timings.csv) report unique logical bytes and allocated bytes from
512-byte blocks summed once per device and inode. APFS may share extents. Sampled
peaks include the endpoints and 750 ms polls, which can miss transients.
Wall time, user plus system CPU seconds and maximum RSS per command come
from `/usr/bin/time -lp`. RSS is not the aggregate concurrent footprint.
The machine was shared. Small time differences are sensitive to load.

## Results

Medians per column. Sizes and RSS in decimal MB, times in seconds.
The last column counts rustc's reused regular CGUs and all regular CGUs
seen in the live compiler processes, excluding the allocator shims.
The first edit establishes the large sessions under the automatic policy.

| Phase | Layout | Logical | Allocated | Session MB | Peak logical | Wall | CPU | RSS | Reuse |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| cold | shared | 374.28 | 383.75 | 0.00 | 374.28 | 33.04 | 114.90 | 651.1 | 0/830 |
| cold | compact | 260.21 | 270.64 | 0.00 | 260.21 | 20.46 | 72.57 | 651.7 | 0/830 |
| noop | shared | 374.28 | 383.75 | 0.00 | 374.28 | 0.44 | 0.26 | 71.0 | 0/0 |
| noop | compact | 260.21 | 270.64 | 0.00 | 260.21 | 0.34 | 0.23 | 70.5 | 0/0 |
| edit | shared | 669.60 | 701.92 | 292.51 | 669.60 | 26.84 | 92.85 | 683.3 | 0/1870 |
| edit | compact | 555.34 | 586.10 | 292.47 | 555.34 | 15.40 | 49.21 | 701.9 | 0/1870 |
| revert | shared | 664.16 | 692.01 | 287.08 | 731.41 | 21.71 | 77.67 | 485.4 | 1352/1870 |
| revert | compact | 549.90 | 579.57 | 287.04 | 618.32 | 12.31 | 37.13 | 486.0 | 1352/1870 |
| library | shared | 696.79 | 724.95 | 287.08 | 696.79 | 4.02 | 6.86 | 534.8 | 0/47 |
| library | compact | 581.13 | 611.08 | 287.04 | 581.13 | 3.74 | 6.45 | 535.3 | 0/47 |
| one | shared | 696.91 | 725.32 | 287.10 | 749.67 | 2.98 | 2.61 | 416.4 | 253/261 |
| one | compact | 581.26 | 610.82 | 287.06 | 634.36 | 1.89 | 2.13 | 416.8 | 253/261 |
| all | shared | 696.96 | 726.03 | 287.15 | 753.76 | 23.96 | 77.77 | 485.6 | 1352/1870 |
| all | compact | 581.31 | 611.27 | 287.11 | 622.66 | 12.39 | 37.90 | 486.7 | 1352/1870 |
| reset3 | shared | 696.95 | 726.02 | 287.14 | 785.10 | 23.41 | 80.44 | 484.2 | 1352/1870 |
| reset3 | compact | 581.30 | 611.25 | 287.10 | 630.78 | 12.10 | 37.40 | 484.2 | 1352/1870 |

The remaining cost is measurable without estimating compression. After
the first compact target's last revert, the [nine dep-graph files](sessions.csv)
alone totalled **227,227,964 bytes**. Another 59,770,080 bytes held query
caches and 104,134 held work product indexes. Even eliminating every other
artifact would exceed the target. Rustc owns these formats. Reducing the
graphs requires separate work at the incremental compiler boundary.
The [previous packing trial](../2026-12-t24-live.md) did not support building
directly from the packed state.

The compiler wrapper records live invocations independently of Cargo stderr
replay and separates metadata probes. Every successful codegen report used
only native units. The five backend LLVM counters and the extra object cache
counter stayed at zero. No-op ran no compilation. Both layouts kept all nine
sessions and reused the same regular units on rollback. The saved space
comes from omitting separate test images and duplicate loose rlib objects.
A requested panic trace can still create a temporary native image. It costs
a separate link, which the build measurements do not include.

## Debugging after rollback

On the first compact target, LLDB stopped on the function
`sync_semaphore::add_permits_open` and the source location
`sync_semaphore.rs:59`. Next stepped to line 60 and the test exited
successfully. The explicit backtrace test showed both
`batch_semaphore.rs:148` and `sync_semaphore.rs:332` and left no temporary
image. The standalone Cargo fixture also checks a panic inside an rlib
and changes a function's return value and its assertion before rerunning.
The existing limits of the backend's line tables still apply to local
variables and types. No restoration step is required.

## Execution cost

After refreshing each first target to account for source timestamp changes
during the other rounds, run the full selection with RUST_TEST_THREADS=1.
Both ran 190 programs and passed 1,607 tests with zero failures and skips.
Neither run compiled new units. The single warm execution of the entire
suite took 70.84 s shared and 73.07 s compact (17.45 and 20.78 CPU seconds).
This sample shows a 2.23 s execution cost across the suite. Loading objects
at startup does work in each process. Keep that cost separate from the
roughly 12 s saved building the full test selection after an edit.
