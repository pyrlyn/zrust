# T55.1. Reusing strict debug dependents

The 50-library workspace reached its first checked answer in **0.757 s median, 1.000 s p95** after a body edit
with an empty target and a prepared set. The 800-library comparison, the 200-library chain and rust-analyzer
remain unmeasured. There is **no result for the under-3 s p95 goal**.

See [the follow-up on small dependents](layout/results.md) for a three-way comparison on wide and deep graphs with local edits and prepared sets.

## Ten paired rounds

Apple M3 Max, macOS 27.0.1, load average 7.0 to 23.1. A runs first in odd rounds, B in even rounds. Seconds
from starting the build through the first checked program exit. The p95 is the slowest observation of ten.
[100 raw observations](reuse-50.csv) and [summary](reuse-50-summary.csv).

| Wide 50 + app | A p50 / p95 | B p50 / p95 | rustc A → B | Store bytes A → B |
| --- | ---: | ---: | ---: | ---: |
| Body, in place | 1.093 / 1.205 | 0.550 / 0.636 | 40 → 1 | 0 → 0 |
| Body, empty target with set | 1.480 / 2.138 | 0.757 / 1.000 | 40 → 2 | 43,670,717 → 87,096,208 |
| API, in place | 1.065 / 1.180 | 1.407 / 1.472 | 40 → 40 | 0 → 0 |
| API, empty target with set | 1.515 / 1.707 | 1.914 / 2.180 | 40 → 40 | 43,670,717 → 87,096,208 |
| Sources only, empty target without set | 1.927 / 2.275 | 2.245 / 2.425 | 51 → 51 | 0 → 0 |

The median body edit saves about half the time. Cargo still schedules 40 units. In place, only c0 compiles.
The prepared set excludes the app package, so that row compiles c0 and app. The API edit adds a public constant
used by the edited function. It recompiles all affected units. The API and cold medians **regress** by 0.32 to
0.40 s. This patch adds a wrapper process on misses, hashes inputs and outputs, and waits for successful dependency
publication before accepting a hit. The measurements do not separate those costs.

Store bytes are logical file lengths in the prepared set. The set keeps both names of files hard-linked in the
target. This almost doubles the bytes it checks. The raw target size counts each inode once and includes local
reuse data. Sources-only builds use a fresh checkout and no saved project artifacts or object cache. They keep
the installed toolchain and the OS page cache.

Each row checks four launches against the independent calculation from the growth fixture. Only the first launch
counts toward total time. The raw answer column records the checked value. For example, round one prints
`m0 133224` from sources, `m0 133146` after the body edit and `m0 133107` after the API edit. Every A/B pair
agrees. A shell counter behind the driver counts live crate compilations. Cargo's progress messages and replayed
diagnostics cannot increment it. Both installations omit the LLVM provider. All five reported LLVM counters are
zero in every row. There is no separate ORC counter. Both native runners link only libSystem, and the candidate
has no undefined LLVM or ORC symbol.

## Reproduction

- Main after [#116](https://github.com/pyrlyn/zrust/pull/116) was `de289ac14c9ed027808b332f5b30901c631ead0a`.
- A (`current`) was [#117](https://github.com/pyrlyn/zrust/pull/117) at `4a4e83f2e6fbc54f618742d91cad82904a844d0e`.
- B (`jit`) was `fced9ee0e2fbe85f78a01f5007fd1ffb87b37507`. The measured harness is
  `91506949f38e3fa5bb20bf217800b5cbc0ec7466`. Both builds use strict native debug with the same pinned tools.
  ReleaseFast builds the compiler itself.

Build A first and retain its installation at `.zig-cache/before` in the candidate checkout. Build B there and run
the harness. Use a new output directory for each series.

```sh
mise install
mise run build -- -Doptimize=ReleaseFast -j4
# Preserve A before building B.
cp -R zig-out .zig-cache/before
# At the candidate revision with the benchmark harness
mise run build -- -Doptimize=ReleaseFast -j4
mise run bench-reuse -- --base .zig-cache/before --out .zig-cache/ab50 --shape wide:50 --rounds 10
otool -L .zig-cache/ab50/{native,base}/bin/zrust-jit
nm -u .zig-cache/ab50/native/bin/zrust-jit
mise run test-reuse
mise run test-frontend-cache
mise run test-bench-cargo
mise run build -- -Doptimize=ReleaseFast test-driver test-reuse test-generics-list test-cargo-sets test-cargo-jit -j3 --summary all
```

[Regression output](reuse-checks.txt) includes a read-only descriptor for the second metadata write. The real
emitter exits before its metadata notification. Through Cargo the failed build starts only c0, leaves no interface
record and succeeds on retry. For the T52 case the test checks that the interface hash is identical, the list bytes
differ, and the dependent and program both compile again. It also checks the warning on restored builds and an
incremental edit of the restored library.

## A chain of 200 crates

Each crate uses the one below it, so an edit at the bottom used to recompile all 200. A is
[#117](https://github.com/pyrlyn/zrust/pull/117) at `4a4e83f2e6fbc54f618742d91cad82904a844d0e`, as above. Seconds
through the first checked answer, p50 / p95. Every answer matched, and all five LLVM counters were zero in every row.

| Deep 200 + app | A | After #118 (`6c6b6d4`), 5 rounds | After the fixes (`87b4ce8`), 3 rounds | rustc A → fixes |
| --- | ---: | ---: | ---: | ---: |
| Body in place | 20.20 / 24.02 | 4.36 / 25.93 | 3.51 / 3.56 | 201 → 1 |
| Body, empty target with set | 26.82 / 27.11 | 5.38 / 14.79 | 3.53 / 4.24 | 201 → 2 |
| API in place | 19.97 / 24.13 | 62.49 / 215.83 | 20.54 / 22.49 | 201 → 201 |
| API, empty target with set | 24.83 / 26.13 | 66.67 / 76.23 | 27.14 / 27.25 | 201 → 201 |
| Sources only | 26.37 / 31.47 | 39.44 / 83.30 | 25.59 / 27.00 | 201 → 201 |

The A column is from the run of the fixes; the run after #118 had its own A rows, with medians of 27.8 to 43.7 s, at
load 13 to 61 against 12.6 to 37.6. Only rows of one run compare.

After #118 an API edit took three times as long: every crate first waited for the whole compilation of the one below,
before it learned that its dependency had changed, and the chain lost the pipelining of metadata. Since `950cc8d` the
crate hashes below are compared first, without a lock. The API edit in place is now as fast as A; with a prepared set
it is still 2.3 s slower, which is the remaining cost of the store. The prepared set holds 332,413,567 logical bytes.
[Rows after the fixes](reuse-200.csv), [summary](reuse-200-summary.csv) and [rows after #118](reuse-200-before-fix.csv).

```sh
mise run bench-reuse -- --base .zig-cache/before --out .zig-cache/ab200b --shape deep:200 --rounds 3
```

## After the parts taken from #130 and #132

`909841c` records a program only when it is a ZJIT launcher and a library only when its archive carries the crate hash
of its `.rmeta` (from #132). `548596d` keeps each output of a record once in a prepared set (from #130). Five
alternating rounds at `548596d`, load 19.5 to 28.0, seconds through the first checked answer, p50 / p95. Every answer
matched and all LLVM counters were zero.

| Wide 50 + app | A (`4a4e83f`) | `548596d` | rustc A → B | Set bytes A → B |
| --- | ---: | ---: | ---: | ---: |
| Body in place | 1.349 / 1.456 | 0.595 / 0.723 | 40 → 1 | |
| Body, empty target with set | 1.765 / 1.841 | 0.807 / 0.821 | 40 → 2 | 43,729,508 → 43,854,147 |
| API in place | 1.390 / 1.542 | 1.386 / 1.700 | 40 → 40 | |
| API, empty target with set | 1.719 / 1.818 | 1.936 / 2.060 | 40 → 40 | 43,729,508 → 43,854,147 |
| Sources only | 2.336 / 2.533 | 2.287 / 2.554 | 51 → 51 | |

The set is now 0.3 % larger than before reuse instead of twice as large. An API edit with a set is still 0.22 s
slower. [Rows](reuse-50-ported.csv) and [summary](reuse-50-ported-summary.csv).

## Outstanding work

Free disk space on the shared machine fell from 6.4 to 4.0 GiB during this run. The
[earlier rust-analyzer results](../t52/results.md) alone use about 3 GB for one target and 1 GB for one prepared
set. The larger series were deferred. The following commands are unrun, and the wide 50 rows above are from before
`950cc8d`. The rust-analyzer mode uses the pinned
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` checkout and the existing editor probe. The private variance edit
preserves behaviour, so a valid LSP answer alone cannot distinguish it from the unedited implementation.

```sh
mise run bench-reuse -- --base .zig-cache/before --out .zig-cache/ab800 --shape wide:800 --rounds 10
mise run bench-reuse -- --base .zig-cache/before --out .zig-cache/ab-ra --checkout "$RA" --rounds 10
```
