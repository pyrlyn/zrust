---
title: "T58. Reusing a direct dependent after a leaf body edit"
tags:
  - zrust
  - research
---

# Reusing a direct dependent after a leaf body edit

See the [wide and deep layout comparison](scale/results.md) for the cost of editing dependent crates.

See the [follow-up on API misses and storage](recheck/results.md) for the current implementation and paired measurements.

**Initial decision on 2026-12-19.** Keep `ZRUST_BODY_REUSE=1` experimental and off by default. In the supported
fixture 38 of 40 scheduled compilations could be skipped while changing the answer. The API case still
requires all 40 and pays for validation and recording. Its median cost rose in both series and the prepared
store grew by 31.2 MB. External load prevents a speed claim. Do not merge as a default.

## Scope and evidence

Main was fast-forwarded from `de289ac14c9ed027808b332f5b30901c631ead0a` to
`caa205cc86942d87a6fd0f23d77e49ce931b2b69`. A is this last main. B is T58 implementation
`4420c68050afa99b11bf832d980f76c9c17eb4cb`. This experiment is independent of the editor experiments.

At intake [#117](https://github.com/pyrlyn/zrust/pull/117) was an open draft based on
`de289ac14c9ed027808b332f5b30901c631ead0a`, head `6c6b6d4f678531957449e9aafc63c2c2afc4a529`.
[Its 50-library experiment](https://github.com/pyrlyn/zrust/blob/6c6b6d4f678531957449e9aafc63c2c2afc4a529/docs/perf/t55/reuse.md)
already reported cold and API costs. Its A was an earlier revision of that branch. The historical 10.5 → 3.9 s
observation is not a baseline for this graph. [#125](https://github.com/pyrlyn/zrust/pull/125) was also an open
draft, base `6fb28f9c1b8523df9b73ac9c034ec6dfde7abe8a`, head `e57f9abb0b783ce2f6dc267c168094d8915fb524`.

This borrows the [metadata notification technique](https://github.com/pyrlyn/zrust/blob/6c6b6d4f678531957449e9aafc63c2c2afc4a529/shim/src/interface_hash.rs)
and parts of [the record checks](https://github.com/pyrlyn/zrust/blob/6c6b6d4f678531957449e9aafc63c2c2afc4a529/src/cargo_reuse.zig).
It uses the existing Zig driver, prepared-set manifest code and frontend fingerprints. Only a leaf without
external project crates can provide a proof. A restored dependent cannot issue a proof to the next level.
The edited leaf and the executable always go through rustc when dirty. Release settings are unchanged.

### Conditions for a hit

1. Require a native incremental dev library with Cargo's known output layout, one source, ordinary
   dep-info/metadata/link outputs and a supported argument list. Reject host tools, test harnesses,
   response files, build-script output directories, foreign externs and missing input proofs.
2. On an eligible leaf, rustc HIR identifies decimal literals in ordinary free functions. Only a tail
   literal or the right operand of a binary tail is eligible. Keep offsets, lengths and every other byte in
   the source key. Exclude const functions, generic functions, inline attributes and expanded spans. The
   fixture changes `x.wrapping_mul(3) ^ 1000` without moving any following source. Other edits can miss safely.
3. Use the pinned [rustc metadata layout](https://github.com/rust-lang/rust/blob/20fe935d50367c0ff8872c2ebfa050c5c99d9201/compiler/rustc_metadata/src/rmeta/mod.rs).
   Combine the source key, tracked flags and encoded metadata after masking the original hash and known file
   checksums. Keep rustc's original identity on unsupported layouts or ambiguous stubs. Write the stub and
   full metadata before forwarding the metadata notification. A failed write aborts the compilation.
   Imported DWARF file checksums are omitted under this option to avoid stale source checksums in a reused object.
4. Publish a leaf proof only after successful exit, checking rustc's source checksum and the completed T52
   generic list. A dependent takes a shared lock on each producer and validates the full current metadata
   and list against its proof. The reuse key includes each leaf's interface hash, generic list digest,
   flags and environment. The driver includes tool paths and file stamps for rustc and its sysroot in a
   separate target namespace, alongside its pinned channel and ZRust tool identities.
5. Check the dependent's working directory, flags, environment, source checksum from dep-info, diagnostics,
   manifest and each restored file. Refuse volatile inputs when rustc records them as source dependencies.
   Stage hard links, validate them, then publish the directory. Preserve diagnostics without replaying old
   backend audit lines as live work. A missing or damaged record falls through to normal compilation.

These checks depend on the pinned compiler's format, Cargo's freshness model and a trusted local build
directory. They do not establish general reuse for arbitrary Rust programs, procedural macros, multiple
source files or arbitrary toolchains. A frontend change requires revalidation.

## Correctness

[Live compiler calls and stdout](checks.txt) come from `mise run test-body-reuse`. The integration fixture
compares bytes 24 through 39 of each `.rmeta` with the hash after the same header in the `lib.rmeta` member
extracted using `ar -p` from the matching `.rlib`. Both libraries are checked after every successful build.
An executable must be a ZJIT launcher and print the independently expected result. A wrapper counts rustc
behind the driver. The reuse check requires the same dependent metadata and archive inodes and retained warnings.

| Change | Required outcome | Observed answer |
|---|---|---|
| Initial build → private body | c0, c1, app → c0 and app, same c1 files | 210 → 211 |
| Public return type, generic, inline | All three compiled each time | 212, 213, 214 |
| Constant, const fn, exported macro | All three compiled each time | 215, 216, 217 |
| Damaged cache, moved lines, environment, dependent source | All three compiled each time | 218, 219, 220, 222 |
| Inject failure writing the second hash, then retry | Failure, no published proof, successful retry | 223 |
| Feature, then compiler identity | All three compiled on each change | 224, 224 |

The compiler test changes the configured executable at the same path, including its `-vV` version response,
and requires a new target namespace without editing sources. Actual compilation remains on the pinned nightly.
This tests a tool replacement, not binary compatibility between nightlies. The shim also tests duplicate stubs,
malformed metadata, checksum ambiguity and tracked option changes.

## Paired runs

One M3 Max, 16 cores, 64 GiB, macOS 27.0.1 arm64. Zig 0.17.1, LLVM 22.1.8 for the compiler build,
nightly-2026-11-24 (`20fe935d50367c0ff8872c2ebfa050c5c99d9201`). The [growth fixture](../growth.md)
has 50 libraries, 60 functions each, a wide graph and one app. Both strict installations build offline and
locked at 16 jobs. They have distinct target and prepared-set directories. Every round starts with a fresh
source tree and empty target, then runs no-op, private body and public API in place. The API adds a public
constant used by the function. Each prepared row independently starts with the original set in a new target.
The set includes libraries and the app session. It excludes the final executable.

Five alternating AB, BA pairs per series. A is `current` and B is `jit`. Each program runs four times,
all checked against the growth model. Total includes the build through Cargo exit and the first launch
through checked program exit. Relaunch is the median of the other three. This program has no LSP.
For example, both arms of round one printed `m0 133224`, `m0 133146` and `m0 133107` after the initial
build, body and API. The compiler and answer logs agreed on every pair.

### Final implementation

Seconds, median [minimum, maximum], five observations per arm per row. The [summary](summary.csv)
also gives ranges for each separate phase, compiler count and storage.

| Case | Build A → B | First launch A → B | Total A → B | Live rustc A → B | B lower |
|---|---|---|---|---:|---:|
| Sources only | 1.956 → 1.872 | 0.092 → 0.102 | 2.098 [2.043,2.140] → 1.981 [1.855,2.158] | 51 → 51 | 4/5 |
| No change | 0.068 → 0.076 | 0.096 → 0.099 | 0.156 [0.155,0.175] → 0.169 [0.155,0.220] | 0 → 0 | 2/5 |
| Body | 0.958 → 0.469 | 0.092 → 0.091 | 1.050 [1.015,1.173] → 0.563 [0.492,0.658] | 40 → 2 | 5/5 |
| API | 1.056 → 1.173 | 0.089 → 0.091 | 1.145 [0.976,1.181] → 1.261 [1.028,1.356] | 40 → 40 | 1/5 |
| Prepared + body | 1.446 → 0.524 | 0.095 → 0.091 | 1.542 [1.446,1.746] → 0.622 [0.611,0.631] | 40 → 2 | 5/5 |
| Prepared + API | 1.465 → 1.704 | 0.095 → 0.094 | 1.560 [1.414,1.665] → 1.793 [1.583,1.857] | 40 → 40 | 1/5 |

[Raw data](reuse.csv), [prepared sets](prepared.csv), [outside CPU](load.csv), [tool hashes](tools.sha256),
[native artifact inspection](artifacts.txt). Median cold target size was 204372587 → 204431070 bytes.
After a body edit it was 202794384 → 204366701 bytes. Targets count each inode once, including reuse data.
The prepared store counts logical file lengths, including multiple names of hard links. It grew from
43691780 to 74893219 bytes (466 → 756 files). The one-off set preparation is outside the paired intervals.

### Replication and cost

The [first series](first/reuse.csv) ran on the same base before the additional ambiguous-stub refusal.
See its [summary](first/summary.csv), [store](first/prepared.csv), [CPU](first/load.csv),
[tools](first/tools.sha256) and [imports](first/artifacts.txt). Five pairs gave total medians of
1.963 → 2.103 s cold, 0.164 → 0.167 s unchanged, 1.050 → 0.621 s body, 1.055 → 1.297 s API,
1.628 → 0.629 s prepared body and 1.542 → 1.731 s prepared API. The two series are reported separately.

The cold direction changed. Across the two series the body row used two compilers every time. The API
row used 40 every time and was slower in nine of ten pairs both in place and with a set. A miss still
checks dependency proofs, records artifacts and hashes their contents. The runs do not isolate individual
costs. No benchmark jobs were scheduled in parallel. External CPU samples taken every three seconds outside
the command group reached 839% in the first series and 832% in the second (one core is 100%). An unrelated
compiler was visible in the second series. The time differences are diagnostic. The consistent API cost,
extra storage and debug checksum tradeoff block promotion even if the body result repeats on an idle machine.

### Backend checks

Each fresh build recorded 51 live compilations and 1573/1573 native units, with zero reused units, no
installed set and zero cache or LLVM activity. The benchmark cross-checks live shim records against Cargo's
scheduled units and verified reuse events. Cargo may repeat audit lines for fresh units. The `success` and
`native` fields on warm rows include that replay. Use `rustc` and `hits` for actual work. All five LLVM
counters and the object-cache count are zero throughout. The installations omit the LLVM backend. For
`zrust-codegen`, `zrust-jit` and `zrust-jit-ld`, `otool -L` showed only libSystem and `nm -u` showed
no LLVM or ORC imports. There is no separate ORC counter. These checks concern native backend work.

## Reproduce

Build `caa205cc86942d87a6fd0f23d77e49ce931b2b69` in a separate clean checkout with `mise install`
and `mise run build -- -Doptimize=ReleaseFast -j4`. Set `BASE` to that absolute `zig-out` directory.
ReleaseFast optimizes the compiler itself. In the T58 checkout on Apple Silicon run the following with
a new output path and no concurrent workloads.

```sh
mise install
mise run build -- -Doptimize=ReleaseFast -j3
mise run test-body-reuse
mise run test-frontend-cache
mise run build -- -Doptimize=ReleaseFast test-driver test-generics-list test-cargo-sets -j3 --summary all
mise run bench-body -- --base "$BASE" --shape wide:50 --rounds 5 --out .zig-cache/body-run
```

The harness enables `ZRUST_BODY_REUSE=1` only in B. To inspect an individual dev build use
`ZRUST_BODY_REUSE=1 ZRUST_REUSE_VERBOSE=1 zig-out/bin/zrust cargo build` twice with an eligible edit.
The local driver tests (11), frontend cache tests (10), generic-list and Cargo-set integration checks
passed. The pinned shim passed 21 nextest tests with one existing ignored cost benchmark.
Clippy completed with 12 warnings in existing code.
