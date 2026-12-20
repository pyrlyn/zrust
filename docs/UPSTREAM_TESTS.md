---
title: "Pinned upstream Rust compiler tests"
tags:
  - zrust
  - guide
---

# Pinned upstream Rust compiler tests

`rustc` has a much larger compiler conformance suite than ZRust's own tests.
This runner is a staged compatibility baseline against the actual upstream
sources, not a replacement for Rust's `compiletest` harness and not a claim
of full Rust compatibility.

The source revision is exactly the commit of ZRust's pinned rustc toolchain:
`rust-lang/rust@20fe935d50367c0ff8872c2ebfa050c5c99d9201`
(`nightly-2026-11-24`). `rustc -vV` must agree. The runner initializes an owned
sparse partial checkout at that exact SHA, fetches the reviewed test files,
and checks every selected file against its independently pinned SHA-256 digest before use. The original Git blob IDs are retained for provenance; the manifest digests were derived from the exact upstream revision only after checking those IDs.
Existing unrelated or dirty checkouts are refused; do not pass a developer's
Rust source checkout. The upstream sources are not copied into this repository.

## Run

Build ZRust first with `mise run build`. Use a **new** report directory on every
run. The owned upstream checkout can be reused unchanged.

```sh
mise run rust-upstream-suite -- \
  --checkout /tmp/zrust-rust-ui-pinned \
  --out /tmp/zrust-rust-ui-smoke-1 \
  --suite smoke --mode both
```

* `smoke` runs five representative files covering array copies, simple
  closures, an enum discriminant, successful frontend checking, and a genuine
  expected type error.
* `reviewed` runs all 46 currently reviewed sources, extending the smoke
  with closure coercions/captures, binary search, wide signed/unsigned
  discriminants, byte literals, array copies/destructuring/patterns, type
  diagnostics, function-item/closure coercion and clone/copy, match guards,
  a debug-info guard case and expected panic tests. Both ordinary and strict providers are tested by default.
* `all-inventory` runs all reviewed sources and emits the complete pinned
  `tests/ui` **Rust source-file** inventory with the rest marked SKIP, not
  executed. Auxiliary sources and revisions mean this is NOT a test count.
  This is a way to track the gap to full upstream coverage explicitly while
  the runner grows safely.
* `--mode auto` selects normal mixed ZRust; `--mode strict` selects explicit
  ZJIT; `--mode both` compares both. Stock is always the oracle.

```sh
mise run rust-upstream-suite -- \
  --checkout /tmp/zrust-rust-ui-pinned \
  --out /tmp/zrust-rust-ui-all-inventory-1 \
  --suite all-inventory --mode both
```

The runner executes serially, with `nice -n 15` and one codegen worker,
no object cache or Cargo incremental work. By default it refuses to start
if one/five-minute host load is at least 20 or free space is below 25 GiB,
and rechecks before each case/provider. It has a per-process timeout (60s
by default) and kills only its own process group if necessary. Lowering the
resource guards is not a way to run on a resource-constrained shared machine;
use a suitably provisioned isolated host instead. A skipped reviewed case is
not a successful suite. No arbitrary upstream source or directive is executed.

## Five hundred tests with a gate

The 46 reviewed files are too few to say how much of Rust works. `tests/ui-subset.txt` lists 500 `run-pass` tests by
path and SHA-256, and this runs them with the same comparison, accounting and guards:

```sh
mise run ui-subset -- --checkout /tmp/zrust-ui-subset --out /tmp/zrust-ui-subset-1 --mode both
```

It prints the pass rate, writes `report.json`, and fails when

* fewer than 90% pass with the default code generator,
* a test fails that the list does not name as a known failure, or a known failure passes,
* stock rustc does not pass a test, which then does not belong in the list,
* strict zjit gives a wrong result. A refusal is counted and does not fail the run.

Like rustc's own harness it asks a test for a successful exit. What the test prints is compared with stock rustc as
well, unless stock prints something else the second time (an address) or the source uses threads.

Hosted CI runs it on Linux. `--jobs` runs several tests at a time, one by default.

Nobody read the 500 sources. What stands in for that: they are rustc's own tests at the pinned commit, their digests are
in the list, and the rule of choice leaves out every source that names files, the network, processes, the environment,
C or assembly code, or another source file. The runner checks the rule again before it runs a test.

The rule (`scripts/rust_ui_subset.py`) also leaves out tests with directives the runner does not support: revisions,
auxiliary crates, flags, hosts. Of the 2,605 that remain it takes 500 at even distances in path order, whatever their
result. After a change of the toolchain pin, write the list again from a rust-lang/rust repository that has the new
commit; the notes in it are kept:

```sh
python3 scripts/rust_ui_subset.py select <rust repository>
```

## Reports

`report.json` records upstream exact revision, stock version, ZRust revision
and hashes of installed driver/backend/shim files, test scope, per-case status,
provider classification, timings, audit counts and aggregate counts.
`results.jsonl` is written after each case; output folders contain individual
stock/ZRust compile and runtime stdout/stderr. `all-inventory` also writes
`unreviewed-ui-sources.jsonl`; those entries are source inventory, not tests
passed or failed. A failed strict test is not disguised as a successful mixed
one. Exit 1 means at least one selected mode did not pass (including reviewed
SKIP); exit 2 indicates a runner/configuration failure.

The supported standalone modes are `run-pass`, `run-fail` with an explicit
expected pattern, `check-pass`, `build-pass`, and a reviewed single diagnostic
`compile-fail`. Run-pass needs exit zero and exact stock output agreement;
run-fail needs a real nonzero exit and expected message from both compilers;
compile-fail needs the expected diagnostic and matching stock error messages
and codes, not an arbitrary compiler failure. Unexpected compiletest
directives fail closed as SKIP. A single explicitly reviewed manifest flag
permits exactly `//@ compile-flags: -g` for a debug-info fixture; arbitrary
flags, revisions or auxiliary inputs are not passed through. Check-pass and compile-fail use metadata-only
emission and are **frontend-only**; they cannot demonstrate backend coverage.

For real codegen, every PASS requires accounted provider telemetry. Labels:

* `native`: all reported CGUs native, no recorded LLVM service or cache.
* `mixed` / `llvm-only`: LLVM compiled some / all CGUs with complete refusal
  evidence; never a native pass.
* `native-cgu-llvm-services`: all CGUs native but another LLVM service ran;
  never a native-only result.
* `strict-refused`: capability refusal, reported FAIL for that strict case.
* `unaccounted`: incomplete/missing evidence, reported FAIL.

The native label has the same scope as `ZRUST_BACKEND_AUDIT`: project-owned
codegen invocations for the fresh test crate, not the prebuilt sysroot, tools
or linker. It is not a proof of eliminating LLVM from the entire Rust build.

## First expanded baseline and fixed-array subslice

Hosted Linux run 47218160011 at commit `20a9462` measured 24/24 stock
passes; auto 23/24 (16 native, four frontend-only, three mixed) and strict
20/24 (16 native, four frontend-only, four capability refusals). The pinned
UI inventory had 21,892 `.rs` paths, of which 21,868 were unreviewed and not
executed. The sole auto failure was
`array-slice-vec/fixed-length-vector-pattern-matching-7784.rs`, which stock
passed; both backends had refused fixed-array MIR subslice projection.

The exact source blob `7d987e92b63aada3818cd4e1f4c583e54c85f08f` also
reproduced the auto compilation error on Apple ARM64. The actual projection
was `[&str; 4] -> [&str; 2]`, absolute range `1..3`, stride 16 bytes. The
shared resolver now accepts only bounds-checked absolute ranges whose exact
result type and compatible layout are already present in the module. It
refuses missing/ambiguous result types and unsupported relative ends instead
of inventing a layout. Both the explicit LLVM provider and strict ZJIT now
compile and run that exact reviewed file on Apple ARM64; the strict audit
has 2/2 native CGUs and zero LLVM services. A standalone fixture additionally
checks copied and borrowed middle elements, mutation boundaries and empty
subslice; unit tests check zero-sized elements, overflow and malformed layouts.
The follow-up exact hosted Linux run 47228936350 at `78ac487` passed all
24 stock and auto cases (17 native, four frontend-only, three mixed), and
strict passed 21 (17 native, four frontend-only) with three genuine native
capability refusals. The formerly failing array pattern is now strict-native
there as well. Full Linux/macOS and Windows subset CI succeeded; unreviewed
inventory remains 21,868 source files with zero executed.

## Apple Silicon baseline

All 46 reviewed cases on an Apple M3 Max, `--suite reviewed --mode both`:

| | Stock | Auto | Strict |
| --- | ---: | ---: | ---: |
| `6a75dea`, before T48 | 46 | 46 (38 native, 3 mixed, 5 frontend-only) | 43 |
| With T48 | 46 | 46 (41 native, 5 frontend-only) | 46 (41 native, 5 frontend-only) |

The three strict failures were `enum-discriminant/discriminant_size.rs`, `repr128.rs` and
`repr128-get-discriminant-issue-43398.rs`. All of them read the discriminant of a `repr(i128)` or `repr(u128)` enum,
which zjit refused as "an integer of 128 bits". `tests/run-pass/wide_discriminant.rs` covers it without the checkout.
The suite says nothing about the 21,846 files of the inventory that nobody has reviewed.

## Roadmap to broader compiler testing

1. Extend the checked manifest with independently reviewed ordinary upstream
   fixtures, Git blob IDs and SHA-256 digests; keep the exact nightly pin in sync.
2. Implement supported directives with tests against upstream compiletest
   behavior: revisions, edition/target filters, expected diagnostics and
   normalized output. Unsupported or unreviewed files remain SKIP, not PASS.
3. Add explicitly reviewed multi-crate auxiliary builds with per-crate audit,
   and separate compile-only/codegen/assembly verification contracts. Use a
   suitable isolated runner for each host target and bounded job count.
4. Integrate upstream compiletest's exact test selection and semantics on a
   pinned compiler checkout once the driver interface can meet it. Run only
   reviewed ordinary cases until broader execution is separately vetted.
   Revisions and auxiliary inputs must be counted as test instances by that
   harness, not guessed from the number of `.rs` source files.

The native-backend draft runs a 46-case hosted Linux reviewed baseline with the complete UI source inventory
as an evidence stage. Hosted scratch uses a 4 GiB floor, distinct from the
25 GiB local guard. All stock/auto tests must pass; genuine strict capability
refusals remain FAIL in the report rather than falsely gating all compatibility
as native. Other strict failures or unaccounted work fail the stage. This
network-fetching stage is limited to that draft while the harness is staged.

Fast runner tests (no fetch, compiler build or network):

```sh
mise run test-rust-upstream-suite
```
