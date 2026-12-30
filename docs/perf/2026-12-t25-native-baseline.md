---
title: "T25: cold provider baseline on Dec 3, 2026"
tags:
  - zrust
  - research
---

# T25: cold provider baseline on Dec 3, 2026

This is a diagnostic baseline, not a controlled speed comparison or a measurement of the 200 MB storage goal.
The measured ZRust revision is `ce8d8c1e12d1a0d1495f85cddd7e344ff51a825e`, after adding provider and refusal
accounting. The native backend is still mixed where required; see [T25](../../plan/T25/task.md).

## Toolchain and environment

Apple Silicon macOS 27.0.1; pinned rustc `1.102.0-nightly (20fe935d5 2026-11-23)`, host
`aarch64-apple-darwin`, stock rustc LLVM 23.1.6 (distinct from ZRust's LLVM 22 provider). The ZJIT dependency
remained at v0.4.0. The local build used `nice -n 15 mise run build -- -j2`; the selected fixtures each requested
`-Ccodegen-units=1`, `-Cdebuginfo=2`, specified `-Copt-level`, and used one codegen worker. At the beginning of the
fixtures the 1/5/15 minute load averages were 12.56/13.53/12.41. No object cache was configured.

Installed binary SHA-256 checksums:

- `zrust`: `5ddfcad59890fafe2177e3f731189109f11e68264f1e3c035d144c7bb1624642`
- `zrust-codegen`: `0f821ef9a8d950fdf1c95f210eea3f1e18aaef5eb143e09eb4cbf46d5322d43f`
- `libzrust_shim.dylib`: `7dd6893b4255aa3952c94dcbff793b957b25fdf0395c18f361428288821c3005`
- `libzrust_codegen_llvm.dylib`: `e563ec6eadd09a3534486462c267c700851ce6d4971d2ead2645bd1eb2e1bc6f`

## Small end-to-end fixture baseline

`mise run bench-backend-audit -- --out <new-scratch-directory>` exited zero. Each successful candidate was
executed and exactly matched the pinned stock compiler's executable exit code, stdout and stderr.

| Case | Build RC | Input units | Native | LLVM compile | LLVM loads | LLVM helpers | Stock runtime parity |
|---|---:|---:|---:|---:|---:|---:|---|
| hello strict O0 | 0 | 2 | 2 | 0 | 0 | 0 | yes |
| hello auto O2 | 0 | 2 | 0 | 2 | 1 | 0 | yes |
| hello strict O2 | 1 (expected) | 2 | 0 | 0 | 0 | 0 | n/a |
| float-to-i128 wide cast auto O0 | 0 | 2 | 1 | 1 | 1 | 0 | yes |
| float-to-i128 wide cast strict O0 | 1 (expected) | 2 | 1 | 0 | 0 | 0 | n/a |
| atomics strict O0 | 0 | 2 | 2 | 0 | 1 | 1 | yes |

All six fixture contracts passed; all cache, helper-inspection and LLVM-version counters were zero. This proves
native-only *owned codegen* for the simple hello fixture, not native-only for Rust as a whole. In particular, both
atomics CGUs were native and strict compilation passed, yet LLVM generated a helper object. Optimized native
compilation and saturating float-to-i128 remain explicitly unsupported. Debug info was requested, but this run
only compares runtime behavior; debugger inspection and full debug fidelity remain separate gates.

## Current real-workload subset (Tokio)

Fresh, unmodified Tokio checkout at `0dfdc6ac20029a0c0271626379504318d4f1c7f2`, lockfile SHA-256
`4293ba00e3ec5983a9fe8b93c332ed383e60013e0acb03dc35a156cb84aad5fc`. Same three integration test targets as the
separate Cargo Slim stock experiment, but this is not a storage or timing comparison: toolchain and output-layout
conditions differ. Scratch target and build directory shared a fresh root; no existing target was changed.

```sh
export CARGO_TARGET_DIR="$TARGET" CARGO_BUILD_BUILD_DIR="$TARGET" CARGO_INCREMENTAL=1 CARGO_BUILD_JOBS=2 CARGO_TERM_COLOR=never
export RUSTC="$ZRUST/zig-out/bin/zrust-rustc" ZRUST_CODEGEN_THREADS=2 ZRUST_INCREMENTAL=always
export ZRUST_BACKEND=auto ZRUST_BACKEND_AUDIT=1 ZRUST_ZJIT_VERBOSE=2
nice -n 15 cargo +nightly-2026-11-24 test --offline --locked -p tokio --features full -vv --config profile.test.debug=2 \
    --test sync_mutex --test sync_semaphore --test sync_mpsc -- --test-threads=1
```

Both `mise run backend-audit` and `mise run zjit-coverage -- --json --require-full-refusals` succeeded on the
complete combined Cargo log. Cargo exited zero; `sync_mpsc` 107, `sync_mutex` 9 and `sync_semaphore` 33 tests
passed, **149/149**, zero failures/ignored. Single run wall 16.19 s (Cargo reports 15.16 s for build), CPU 29.27 s;
`/usr/bin/time -lp` reported 517,832,704 bytes maximum resident set size (not aggregate parallel RSS). No
performance claim: shared workstation and one run. The retained target is approximately 278 MiB allocated.

| Provider accounting | Measured |
|---|---:|
| Successful codegen process summaries | 84 |
| Entirely native observed process summaries | 37 |
| Requested CGUs | 891 |
| Native CGUs | 824 (92.48%) |
| LLVM compile requests | 67 |
| LLVM provider loads | 47 |
| LLVM helper-generation requests | 31 |
| Cache hits, helper inspection, LLVM version requests | 0 |

Refusal accounting exactly matches the provider compile count: 827 refusals in 67 CGUs, with 48 single-reason,
17 two-reason and 2 three-reason units. There were **zero incomplete reports or orphan details**. All reported
units were accounted for by native plus LLVM; the gate applies to the observed codegen processes, not to
external toolchain binaries or CGUs not started by rustc.

| Current refusal reason | CGUs | Occurrences | Sole blocker |
|---|---:|---:|---:|
| Non-scalar passed directly | 33 | 521 | 17 |
| C-variadic function | 16 | 54 | 12 |
| SIMD intrinsic family | 12 | 205 | 1 |
| Unsupported 128-bit integer operation | 8 | 21 | 3 |
| `llvm.aarch64.isb` | 6 | 6 | 5 |
| Linker-kept static | 5 | 5 | 5 |
| Narrow stack integer on Apple AArch64 | 3 | 7 | 3 |
| `bswap` | 2 | 4 | 1 |
| `ptr_mask` | 2 | 2 | 1 |
| `ctpop` of 128-bit integer | 1 | 2 | 0 |

The first bounded lowering candidate is `bswap`: pure integer permutation, a known refusal in the current
source and this fresh real workload. Supporting it alone is projected to move one of 891 CGUs (92.48% to
92.59%), not eliminate LLVM providers or materially improve target storage. Larger ABI, variadic and target
instruction gaps need dedicated correctness contracts; atomics remain a native-helper migration despite no
atomic-intrinsic first refusals in this subset. Full Tokio, additional targets, release and incremental
edit/revert remain unmeasured in this Dec 3 baseline.

## First implemented N1 increment: native byte swap

The new `tests/run-pass/bswap.rs` first reproduced a real strict-ZJIT compile error with the baseline binary:
`the intrinsic bswap is not supported by zjit`. The native lowering then added masked byte/word/half permutations
for 8/16/32/64-bit integers and reverses both 64-bit halves of 128-bit values. It uses existing ZJIT integer
operations (no dependency bump, helper calls or LLVM support). Output is stored at the source integer width;
sign extension cannot bleed into a narrow permutation. The fixture covers signed/unsigned widths, `usize`/
`isize`, both 128-bit halves, zero, all ones and double reversal.

After rebuilding, strict compilation passed with two native units, zero LLVM provider requests of every kind,
zero cache hits. The resulting executable printed `bswap ok`, matching the pinned stock executable's exit status,
stdout and stderr exactly. The new `zrust-codegen` SHA-256 is
`56f647f0f4ffa53db3b8e65e921746aeef7716c9b27902f1172b84025838494d`.
The existing multi-refusal fixture `many.rs` also compiled and ran in mixed mode; five occurrences remained
across four distinct reasons, and no `bswap` refusal remained. Updated the integration expectation accordingly.

Re-ran the same pinned Tokio three-test selection in a *different* empty scratch target, same command and flags:

| Result | Before | After byte swap | Change |
|---|---:|---:|---:|
| Runtime tests passed | 149 | 149 | 0 |
| CGUs | 891 | 891 | 0 |
| Native CGUs | 824 (92.48%) | 825 (92.59%) | +1 |
| LLVM compile requests | 67 | 66 | -1 |
| `bswap` refusal occurrences | 4 | 0 | -4 |
| Total refusal occurrences | 827 | 823 | -4 |
| LLVM helper requests | 31 | 31 | 0 |
| LLVM provider loads | 47 | 47 | 0 |
| Reported processes, entirely native | 84 / 37 | 84 / 37 | 0 |

All 149 runtime tests passed again, with zero failures or ignores; both accounting scripts exited zero with no
incomplete or orphan reports. The one-unit improvement is exactly the earlier projected count. Wall 16.33 s,
CPU 28.80 s, maximum resident set size reported by `/usr/bin/time` 519,684,096 bytes; one shared-machine run
per case does not support a speed/RSS claim. Both retained target roots are about 278 MiB allocated. This small
increment does not remove LLVM provider loads or prove native-only Tokio; the higher-impact ABI/variadic/atomic
helper tasks remain. The full cross-platform CI suite is required before merge.

## Native leaf atomic helper service (Apple AArch64)

The `a11df51` byte-swap baseline passed the full Linux/macOS CI, including all six provider fixtures, and the
Windows subset ([run 47121571532](https://github.com/pyrlyn/zrust/actions/runs/47121571532)). The remaining cost of
31 LLVM helper-generation requests justified a targeted provider migration rather than a new backend rewrite.
A read-only inventory of the retained baseline found 32 helper-object paths, 26 unique filesystem inodes;
`llvm-nm --defined-only` counted 66 load, 30 store and 64 fence symbol definitions across those retained objects,
and 180 strong/60 weak compare-exchange, 74 xadd, 36 xsub, 55 xchg definitions. Four retained objects were
load-only and one used only fence/load/store. The retained object inventory is incomplete relative to the 31
provider requests (archives/links may change retention), so it is not an exact prediction of the improvement.

The first native service supports Apple AArch64, only when the complete set can use aligned 8/16/32/64-bit
load/store/fence leaf helpers. These preserve the existing pointer-in-X0/store-value-in-X1/zero-extended-load-in-X0
C ABI and weak/hidden symbols. `llvm-mc --triple=aarch64-apple-darwin --show-encoding` independently verified
the baseline Armv8 instruction words. The old LLVM-generated objects showed LDR/STR, LDAR for SC load, STLR for
release/SC store, and either LDAPR for acquire load or DMB ISHLD for acquire fence on this CPU; the new LDAR and
full DMB ISH mappings are conservative. No change to the Rust source memory order or helper call ABI. A native
leaf never touches SP or LR and gets a frameless compact unwind entry from the existing ZJIT object writer.

The prior binary compiled the new `atomic_leaf.rs` fixture with 2 native CGUs but 1 LLVM helper-generation
request and 1 provider load. After rebuilding with the native emitter, the same fixture compiled with 2 native
CGUs and **zero LLVM requests of every kind**, then ran with exit zero and `atomic leaf ok`, exactly matching
both the prior executable and pinned stock rustc. It includes all widths, signed negative values, pointer
load/store, volatile atomics and the permitted load/store/fence orderings. Unsupported RMW/CAS and the complete
existing atomics fixture still use the old whole-object provider. All seven direct provider fixtures passed.
`mise run test-native-atomic-encoding` passed six focused tests; `zig build test-native-atomic-object -j1`
passed independently of the full compiler build. The latter inspects Mach-O bytes/symbol names, leaf unwind,
selection and rejection. The full local build was also successful.

The retained new `socket2` helper object was independently disassembled and inspected with `llvm-objdump`:
three weak/hidden load symbols, relaxed `ldr x0,[x0]`, acquire and SC `ldar x0,[x0]`, each followed by `ret`.
Each function has an 8-byte compact unwind entry (`0x02000000`, frameless). New codegen binary SHA-256:
`176e567799df9cf4c9f010a05ac59d3cdf981e336d77ee9fbf98c92b97f4b1fe`.

The identical three-target Tokio diagnostic was run in another fresh scratch target (same pinned source/lock,
Cargo and two jobs, full debug request, incremental=always, no object cache). Results:

| Metric | Byte-swap baseline | Native leaf helper emitter |
|---|---:|---:|
| Passed runtime tests | 149 | 149 |
| Codegen process summaries | 84 | 84 |
| Native-only process summaries | 37 | 40 |
| Native CGUs | 825 / 891 | 825 / 891 |
| LLVM compile requests | 66 | 66 |
| LLVM helper-generation requests | 31 | 24 |
| LLVM provider loads | 47 | 44 |
| Refusal occurrences | 823 | 823 |
| Cache hits / inspection / version requests | 0 / 0 / 0 | 0 / 0 / 0 |

Seven fewer LLVM helper requests (22.6% of the prior helper service count), three fewer LLVM loads and three
additional completely native observed processes. Both accounting scripts exited zero and the refusal inventory
has no incomplete or orphan records. Wall 16.83 s, CPU 30.34 s, maximum resident set size 520,306,688 bytes;
this single shared-machine run does not establish a speed regression or improvement. Full suite and
cross-platform CI for this increment remain pending. This does not remove LLVM inspection for cached/reused
objects, prove all atomic operations native, or establish full memory-model parity under contention. RMW/CAS
and other targets remain explicit fallback, and the next standalone memory-order/threaded tests are necessary
before broadening selection.

## Native wrapping fetch-add/sub and independent contention fixture

The next scope adds only wrapping 8/16/32/64-bit fetch-add/sub to the Apple AArch64 native helper set. The
existing helper ABI takes pointer X0 and 64-bit operand X1, returns old bits X0. Native encoding uses X2 for
old, X3 for new and W4 for store-exclusive status, with width-correct zero-extending load and truncating store.
`llvm-mc --show-encoding` independently confirmed each width, exclusive instruction, arithmetic and branch
back (`CBNZ W4,-12`). For memory-order validation, baseline ARMv8 LLVM compilation of `__atomic_fetch_add`
with `-target aarch64-unknown-linux-gnu -march=armv8-a -mno-outline-atomics -O2 -S` independently chose
LDXR/STXR (Relaxed), LDAXR/STXR (Acquire), LDXR/STLXR (Release), LDAXR/STLXR (AcqRel and SeqCst).
The native helper uses the same acquire/release instruction pairs and no CPU-specific LSE dependency. Native
scope is deliberately still Apple AArch64 only; other operations/targets remain whole-object LLVM fallback.

The old leaf-only compiler compiled `atomic_rmw_leaf.rs` with 2 native CGUs but 1 LLVM helper and load. The
rebuilt compiler compiled it with 2 native CGUs and zero LLVM provider requests; the runtime matched pinned
stock compiler byte-for-byte (`atomic rmw leaf ok`, empty stderr, exit zero). Cases include all five orderings,
signed/unsigned wraparound and narrow signed old values. Seven encoding/selection/ABI fixtures and the
independent object-writer test passed; all eight end-to-end provider fixture contracts passed.

The new standalone helper fixture dumps the RMW crate's ZRMIR, compiles its unit and native helper object with
`zrust-codegen` and verifies the strict audit is one native unit, zero LLVM requests. It then links the exact
helper object into a *stock rustc* threaded executable. All 40,000 contended increments and 40,000 contended
decrements returned distinct old values in the expected ranges and reached the right final counter. 128 native
release RMW→native acquire-load handoffs and 128 stock release-store→native acquire-RMW handoffs observed
the expected payload; a deadline prevents an indefinite handoff test. This establishes real machine-code
contention and stock interop, not a formal proof of all possible weak-memory interleavings. The native helpers
use no stack/calls or nonvolatile registers, and the retained `sync_mutex` helper object was independently
inspected: weak-hidden symbols, LDXR/ADD/STXR/CBNZ/MOV/RET and a 24-byte frameless (`0x02000000`) compact
unwind entry. New codegen SHA-256:
`5bd01bbca52ff452bb81250913996490be5a8bdecb1e6f4f21aadf0a078828e7`.

The same three-target pinned Tokio diagnostic ran in another fresh scratch target, same debug/incremental flags
and two jobs, without overlapping a separate compiler workload:

| Metric | Leaf-only baseline | Native fetch-add/sub |
|---|---:|---:|
| Passed runtime tests | 149 | 149 |
| Complete codegen process summaries | 84 | 84 |
| Fully native observed processes | 40 | 47 |
| Native CGUs | 825 / 891 | 825 / 891 |
| LLVM compile requests | 66 | 66 |
| LLVM helper-generation requests | 24 | 13 |
| LLVM provider loads | 44 | 37 |
| Refusal occurrences | 823 | 823 |
| Cache / inspection / version requests | 0 / 0 / 0 | 0 / 0 / 0 |

Eleven fewer helper-generation requests in this step (45.8% fewer than the leaf-only baseline); combined with
the first native helper slice, 31→13 (58.1%). Seven fewer LLVM loads in this step, ten fewer than before native
helper generation. Both accounting scripts passed with zero incomplete/orphan records. Wall 18.30 s, CPU 30.74 s,
maximum resident set size 518,701,056 bytes; single shared-machine samples do not establish speed/RSS change.
The full latest cross-platform CI remains pending, as do native CAS/other RMW operations, broader memory-order
verification, LLVM-independent helper inspection and cache identity. See T25 for the explicit CAS contract.


## Native strong/weak compare-exchange (CAS)

The Apple AArch64 helper emitter now supports both strong and weak CAS across the four
supported widths and all 15 valid success/failure ordering combinations. A weak helper may
perform strong semantics, preserving the existing ABI: return old memory bits, caller compares
with expected. The native exclusive loop normalizes narrow expected values with CMP UXTB/UXTH,
uses LDAXR if either order has acquire semantics and STLXR if success requires release or the
failure order is SeqCst. A mismatch executes CLREX with no store; failed store-exclusive
retries. The independent assembler verified the nine instruction words and branch
displacements. The new encoding suite (8 tests total) verifies 120 width/order/kind combinations,
refuses release/acq-rel failures, unsupported width and volatile CAS. The Mach-O writer
independently passed symbol, full 36-byte code, unwind and fallback tests.

Full local compiler build from `adc2ea826d098a665e76cdf633071fef76c55180` passed.
The strict `atomic_cas_leaf.rs` fixture ran with identical stdout/stderr/status to pinned stock Rust.
It tested all legal orderings, success and mismatch, narrow signed values, strong/weak, and
pointer CAS. Audit: one native process, 2/2 native CGUs, zero LLVM load/compile/helper/inspection/
version requests, zero cache hits. All nine provider contracts passed. The standalone
`test-native-atomic-cas` target linked the exact native-only helper object into stock Rust, verified
raw upper-bit truncation, 40,000 strong + 40,000 weak contended updates with unique old values,
128 native-success-release→stock-acquire handoffs and 128 stock-release→native-mismatch-acquire
handoffs. This is real-machine stress evidence, not an exhaustive memory-model proof.
Independent disassembly of the retained `wait-timeout` helper object showed weak private
external CAS symbols, exclusive loop, CLREX and 36-byte frameless compact unwind (0x02000000).

Same pinned fresh Tokio subset, same flags and low-priority two-job workload:

| Metric | Native add/sub | Native CAS |
|---|---:|---:|
| Passed runtime tests | 149 | 149 |
| Complete codegen process summaries | 84 | 84 |
| Fully native observed processes | 47 | 48 |
| Native CGUs | 825 / 891 | 825 / 891 |
| LLVM compile requests | 66 | 66 |
| LLVM helper-generation requests | 13 | 11 |
| LLVM provider loads | 37 | 36 |
| Refusal occurrences | 823 | 823 |
| Cache / inspection / version requests | 0 / 0 / 0 | 0 / 0 / 0 |

Native helper generation across all three increments reduced 31→24→13→11 (64.5% fewer);
provider loads 47→44→37→36. Whole-set selection still applies; `tokio` and other objects
requiring unsupported exchange/bitwise/min/max helpers may still use LLVM for their complete
helper set. No change to native CGU coverage. Wall 18.30 s, CPU 31.10 s, maximum resident set
size 519,684,096 bytes. A single shared-machine diagnostic does not establish performance change.
New codegen SHA-256: `dcc22b9e545800af697f1cec8f2ab3a1e76a8b646b8709454c4c279285ea5c73`.
Full cross-platform CI remains pending.


## Native exchange and bitwise RMW: zero helper generation in this fresh Tokio subset

The retained previous Tokio helper symbol inventory found eleven remaining helper sets containing
exchange and/or AND/OR/XOR; no min/max. The Apple AArch64 implementation adds five operations
(exchange, AND, OR, XOR, NAND) for 8/16/32/64 bits and all five RMW memory orders. The existing
exclusive loop returns the original zero-extended value and truncates the replacement at its
store width. MOV/AND/ORR/EOR construct the updated value; NAND uses AND followed by MVN, with
an adjusted retry branch. Independent llvm-mc verified exact operation words and displacement.
All nine encoding tests, including the new 100-case width/order/operation matrix, and the
standalone object writer tests passed. Retained futures-executor Mach-O showed weak/private
exchange symbols with the exclusive loop; linked fixture disassembly confirmed the narrow
NAND seven-instruction loop. No optional LSE instructions are required.

Local two-job compiler rebuild from `157d444b32426cd34c136bbf7f5379eea6f2f946` passed.
The old compiler ran the new strict fixture with two native CGUs, one LLVM helper request
and one LLVM load. Rebuilt compiler: 2/2 native, zero LLVM requests of every kind, exact
runtime status/stdout/stderr match to pinned stock Rust. Fixture covers signed/unsigned
widths, negative masks, pointer exchange, all five orders and old/result values. All ten
provider contracts passed. The generated native-only object linked directly to stock Rust
and passed 40,000 exchange updates (permutation of all old values + final value), 40,000
NAND toggles (old-value counts), 96 independently contended AND/OR/XOR bit updates,
raw upper-bit ABI truncation and 128 each native release→stock acquire and stock
release→native acquire handoffs. These are stress/differential tests, not a formal proof.

Same compile selection/flags/pinned Tokio revision, new fresh scratch target:

| Metric | Native CAS | Native exchange/bitwise |
|---|---:|---:|
| Passed runtime tests | 149 | 149 |
| Complete codegen process summaries | 84 | 84 |
| Fully native observed processes | 48 | 52 |
| Native CGUs | 825 / 891 | 825 / 891 |
| LLVM compile requests | 66 | 66 |
| LLVM helper-generation requests | 11 | 0 |
| LLVM provider loads | 36 | 32 |
| Refusal occurrences | 823 | 823 |
| Cache / inspection / version requests | 0 / 0 / 0 | 0 / 0 / 0 |

Across the four helper increments, LLVM helper-generation requests fell 31→24→13→11→0
and provider loads 47→44→37→36→32. **This removes helper generation via LLVM from the
measured fresh Apple AArch64 Tokio subset only**, not LLVM compilation or helpers for all
targets/programs (min/max remain fallback), warm/reuse inspection, object-cache identity,
optimized code generation, debug parity, or the broader backend dependency. Both accounting
scripts passed with zero incomplete/orphan refusals. Wall 16.06 s, CPU 28.14 s, maximum
resident set size 520,093,696 bytes; no speed claim from one shared-machine diagnostic.
New codegen SHA-256: `ab0f410857469cba2f25c41a5062abbd84d578c3f967b0c0f0dc25b76de5170e`.
Full CI pending.


## Native Mach-O helper inspection on incremental and object-cache reuse

A separate actual fixture isolated the provider service left behind after native atomic helper
generation. It copies `atomic_bitwise_leaf.rs` to a scratch source and invokes the strict
backend with -Cincremental, one codegen unit, debug level 2, then repeats unchanged, changes
an output string and reverts. The same old compiler was also used with a persistent isolated
object cache for one fixed dumped ZRMIR, compiling cold then fetching the identical input.

| Fixture phase | Old LLVM inspect | Native inspector LLVM inspect | Old/new LLVM load | Runtime/output |
|---|---:|---:|---:|---|
| Incremental cold (2 native CGUs) | 0 | 0 | 0 / 0 | pass |
| Incremental unchanged (1 native allocator CGU) | 1 | 0 | 1 / 0 | pass |
| Incremental edit (2 native CGUs) | 0 | 0 | 0 / 0 | edited expected output |
| Incremental revert (2 native CGUs) | 0 | 0 | 0 / 0 | original expected output |
| Object cache cold (1 native) | 0 | 0 | 1 / 1 | byte-identical CGU and helper |
| Object cache warm (1 cache hit) | 1 | 0 | 1 / 1 | byte-identical CGU and helper |

Object cache identity still requests LLVM version, so this is not a zero-LLVM cache hit. The
warm incremental build, unlike the object-cache case, now requests zero LLVM services.

The reader uses the standard Mach-O header/symbol-table definitions, validates bounds and
terminators, and reads only a header first for unsupported formats. Thin little-endian ARM64
relocatable objects up to 64 MiB can use native symbol inspection; unsupported, missing or
empty tables retain existing LLVM fallback. A malformed recognized table fails without
merging a partial registry. The reader scans definitions and references using the same helper
name parser. It is not a general Mach-O validator. Synthetic malformed bounds, names, empty
tables, file-level unsupported/truncated input, no partial registry update, and generated
Mach-O roundtrip passed. The focused encoding/reader suite passed 31/31 tests, standalone
writer and full local compiler rebuild passed. The new CI-integrated
`test-native-atomic-symbols` target passed all cold/warm/edit/revert, cached byte-equality and
malformed-helper failure checks on the final rebuilt binary.

Independent parity check on the old LLVM-produced and native-produced retained
futures-executor Mach-O helper files: both recovered exactly the same 130-symbol union with
the fixture and emitted byte-identical helpers with zero LLVM provider requests. Old/new
cache outputs also matched byte-for-byte from the exact same ZRMIR:
CGU SHA-256 `f949f1e784df2eb394d9e6735b22a67f8a0e9e85373800d7589e3135e8c765c3`;
helper SHA-256 `710884e94c1a3afb9d638b98b073800d95f45987f42d721ab6bb01863038ccd1`.
Tested code `ce7b3794e8ed628286912bb29d54a8cac6cc9590`; codegen SHA-256
`90028dce48b1fe5bb213bb185329fd33f3a9b9ce6580ede420ad06f98c1d8a03`.
Bounded real Tokio warm/edit audit and full cross-platform CI are still pending; no
claim of removal of LLVM compile, inspection on other object formats, or cache identity.


## Strict native cache identity without LLVM

The previous native inspector removed object symbol inspection from strict ARM64 Mach-O
cache hits, but cache startup still loaded LLVM and asked its version. A separate
versioned strict-native key domain now hashes the native codegen executable, output kind
(including helper capability) and the module bytes. No LLVM-produced CGU can be admitted
in strict mode, and helper objects are regenerated separately. The old strict namespace
misses safely; mixed/LLVM namespace and key formula remain unchanged. If a strict cache
hit cannot recover helper symbols (e.g. an unsupported format with no LLVM installed),
it is rejected and the module compiled normally, not a new warm-only build failure.

All 12 standalone object-cache tests passed, including namespace segregation, rebuild,
module and helper-capability invalidation, and hit rejection accounting. Full local
compiler build from `0fbe85a7e62a5b78f0cba52887ca648815486371` passed. Four
end-to-end targets passed: `test-native-cache-lone`, `test-cache-provider-segregation`,
`test-native-atomic-symbols` and `test-helpers`. They include a native executable in an
isolated directory with no LLVM half, cache-capability segregation, shared-directory
auto fallback that still strictly refuses the unsupported ZRMIR, and the old helper set
still requiring LLVM generation (without a version request).

Independent direct run with the exact previously retained bitwise ZRMIR and a copy of
the new codegen executable with **no LLVM half beside it**, fresh scratch cache:

| Phase | Native CGUs | Hits | LLVM loads | Compile / helpers / inspection / version |
|---|---:|---:|---:|---:|
| Old cache cold | 1 | 0 | 1 | 0 / 0 / 0 / 1 |
| Old cache warm (before native inspector) | 0 | 1 | 1 | 0 / 0 / 1 / 1 |
| New strict native cold | 1 | 0 | 0 | 0 / 0 / 0 / 0 |
| New strict native warm | 0 | 1 | 0 | 0 / 0 / 0 / 0 |

Cold and warm CGU/helper objects were identical to one another and byte-for-byte
identical to the original old cache outputs (CGU SHA-256 `f949f1e784df2eb394d9e6735b22a67f8a0e9e85373800d7589e3135e8c765c3`,
helper SHA-256 `710884e94c1a3afb9d638b98b073800d95f45987f42d721ab6bb01863038ccd1`).
New codegen SHA-256 `c3544ec58177a8fe579451be9fec5b8f389502b240b22a5e3b3aca45818d9d67`.
This proves strict native-cache reuse for the supported fixture, not for mixed mode
or all targets/helper sets. No real incremental Tokio or performance result in this
slice; that and cross-platform CI remain pending.


## Native ptr_mask (one real sole-blocker CGU removed)

The previous full refusal inventory identified two ptr_mask occurrences in two
CGUs, one sole blocker: the std rwlock queue read_unlock closure emitted for tokio.
The pinned intrinsic signature is `ptr_mask<T>(*const T, usize) -> *const T`.
The thin default-address-space pointer bits and unsigned pointer-width mask are
lowered directly through ZJIT's full-register AND; the result remains pointer-typed.
The public const/mut wrapper casts the data pointer and restores metadata itself.
No dereference, alignment assumption or integer-address exposure is introduced.
Non-default address spaces remain refused.

The fixture covers every tag in a 16-byte aligned allocation, valid recovered
read/write, const/mut pointer APIs, zero/all-one/high/alternating masks compared
only as addresses. Pinned stock ran successfully; optimized stock assembly and
independent llvm-mc both showed AND X0,X0,X1 (0x8a010000), RET. The old mixed
ZRust ran the same fixture with 1/2 native CGUs, one LLVM compilation/load, and
exactly two ptr_mask refusals (no others). Full compiler rebuild from
`57bb6eacdecdd6842a343dd1bbae48910bc3ead8` passed. Strict fixture then ran
with two native CGUs, zero LLVM/cache requests, exact runtime parity to stock.
All eleven provider fixtures passed. Independent disassembly of both actual
native const/mut core mask functions confirmed the same full-width AND opcode.

Same fresh pinned Tokio test selection and flags:

| Metric | Native bitwise baseline | Native ptr_mask |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 52 | 52 |
| Native CGUs | 825 / 891 | 826 / 891 |
| LLVM compile requests | 66 | 65 |
| LLVM provider loads | 32 | 32 |
| LLVM helpers / inspect / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 823 | 821 |
| ptr_mask refusals | 2 | 0 |

Native CGU coverage is 92.70% for this bounded subset, not whole-Rust parity.
Both accounting scripts passed, no incomplete or orphan refusals. Wall 17.74s,
CPU31.37s, maximum resident set 519,323,648 bytes; no speed claim from one sample.
New codegen SHA-256 `716f5d6f4a98ad792c859f06a6e26961bcba11d75d4ac243d2c915cbfdaf3849`.
ISB remains a separate target-specific side-effecting instruction/barrier gap.
Cross-platform CI for this increment pending.


## Native AArch64 ISB SY (five real sole-blocker CGUs removed)

The ptr_mask-stage full refusal inventory had six LLVM ISB occurrences in six CGUs,
five sole blockers. Pinned stdarch passes the literal i32 immediate 15 (SY). The
existing ZJIT assembler supports the ISA instruction but its IR lacks a side-effecting
ISB operation. The new lowering defines an 8-byte local leaf per CGU and issues an
opaque side-effecting call; no new runtime dependency, atomic helper or exported symbol.
It is not replaced by DMB or a no-op. Strictly require AArch64, literal i32 SY=15 and
unit return with normal edge. All other immediates/targets remain refused. The helper
name is checked against source and existing object symbols to prevent collision;
a colliding source forces existing whole-unit fallback. Independent llvm-mc confirmed
`ISB SY; RET` (0xd5033fdf, 0xd65f03c0). DCE retains opaque calls, LICM keeps them
fixed and GVN invalidates memory across them.

Pinned stock fixture ran successfully; optimized stock exported function disassembled
to ISB/RET. Old mixed ZRust ran the same fixture with 1/2 native CGUs, exactly one
ISB refusal and one LLVM compilation/load. Rebuilt compiler from
`c187a9a8f85c4d2631bb602b5db44a3e8d7cabb4` passed. Strict fixture runtime matched
stock exactly, 2/2 native CGUs, all LLVM counters and cache zero. All twelve provider
contracts passed. Independent object-writer tests for both Mach-O and ELF verified
local helper binding, exact bytes, real ZJIT-generated caller relocation despite
unused result, and compact unwind or .eh_frame. Actual `test-native-isb` target
verified real ZRMIR literal, native Mach-O local symbol, branch relocation and 8-byte
frameless unwind; mutated non-SY immediate and colliding user symbol strictly refused,
and mixed fallback kept the user's original function working. Linked executable
disassembly independently confirmed non-external helper with exact ISB/RET.

Same fresh pinned Tokio test subset and original flags:

| Metric | Native ptr_mask | Native ISB |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 52 | 55 |
| Native CGUs | 826 / 891 | 831 / 891 |
| LLVM compile requests | 65 | 60 |
| LLVM provider loads | 32 | 29 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 821 | 815 |
| ISB refusals | 6 | 0 |

Native CGU coverage is 93.27% for this bounded subset, not whole-Rust coverage.
Both accounting scripts passed, no incomplete/orphan refusal records. Wall 17.26s,
CPU30.24s, maximum resident set 520,830,976 bytes; one shared-machine run is not a
performance claim. Codegen SHA-256
`5d5be2b59109d3b8e2d992d724274417f6fd50597007deadc71a734bbcf1f55c`.
Cross-platform CI remains pending.


## Fixed-only direct Darwin C variadic calls (five further sole blockers removed)

The ISB-stage inventory identified 13 sole-variadic CGUs, five of which call only
the pinned std debug assertion's `fcntl(fd, F_GETFD)` with zero unnamed arguments.
The shim already records per-call C variadic ABI and fixed_count. Independent
pinned stock Rust stdin-to-assembly oracle: fixed-only get moves command 1 into
W1 before branching to fcntl; extra-argument set allocates a stack frame and STR X1
at SP before loading command 2 and calling fcntl. Darwin unnamed extras cannot
be treated like regular GP named arguments.

The narrow gate accepts only ordinary direct C-variadic calls on Apple AArch64
with fixed_count equal to the actual ABI argument count, at most eight direct GP
scalar fixed args (32/64-bit integers/default-space pointers) and scalar or
ignored return. Variadic definitions, indirect calls, nonempty extras, other
targets, FP/aggregate/stack argument cases still refuse. All existing call-site
argument and return validation is preserved.

Pinned stock and old mixed fixture ran `fcntl(F_GETFD)` on new process-owned pipe
descriptors; old audit 1/2 native CGUs, exactly two variadic refusals, one LLVM
compile/load. Rebuilt compiler from `4d3202d9f7db2d1515ef778308cda58a1f343b24`
passed. Strict fixture 2/2 native, zero LLVM/cache requests, byte-exact runtime
parity with pinned stock; all thirteen provider contracts passed. Independent
disassembly of actual native linked fixture confirmed both fcntl calls use
fd in X0 and command 1 in X1, BL to the linked fcntl stub. Independently compiled
C ABI oracle (fixed i32/u64/pointer and u64 return) passed strict native/runtime
parity; genuine nonempty vararg read via C va_list and indirect fixed-only call
both strictly refused and mixed fallback matched stock. The control-only Rust
fixture declaration warning was removed in `f9db2831fbf448f8cbee8565c25f5b21d6b6b267`
and the targeted C ABI test passed again.

Same fresh pinned Tokio subset, original flags, two low-priority jobs:

| Metric | Native ISB | Fixed-only Darwin variadic |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 55 | 59 |
| Native CGUs | 831 / 891 | 836 / 891 |
| LLVM compile requests | 60 | 55 |
| LLVM provider loads | 29 | 25 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 815 | 796 |
| C variadic refusals | 54 | 35 |

Native CGU coverage is 93.83% for the bounded subset, not whole-Rust parity.
Both accounting scripts passed, zero incomplete/orphan records. Wall 14.94s,
CPU27.02s, maximum resident set 519,077,888 bytes; single sample, no speed claim.
Codegen SHA-256 `61ed6ff0565949f577004e66ff6a710395afe366eb4d17785f1ba39ca40cf871`.
True Darwin variadic stack arguments remain eight sole-blocker CGUs; a later
ABI implementation must model their exact stack layout rather than weaken this
gate. Cross-platform CI remains pending.


## Native Mach-O linker-kept statics (five proc-macro sole blockers removed)

The fixed-only variadic-stage full inventory recorded five sole refusals of
`used(linker)` registration statics in proc-macro CGUs. The actual previous
LLVM-produced tokio_macros object showed defined external N_SECT
`___rustc_proc_macro_decls_2ffe8183e0105446__` with n_desc NoDeadStrip (0x20).
The pinned native writer already emits MH_SUBSECTIONS_VIA_SYMBOLS, but
did not carry the per-symbol retention bit. This increment marks only the
exact source linker-kept statics in generated thin little-endian ARM64 MH_OBJECT
symbol metadata, after ordinary native definitions. The shared checked table
parser validates names, all string indices, segments/section ordinals and
selected symbol values; missing, undefined, duplicate, malformed or unsupported
inputs fail before any metadata change. It transactionally ORs only N_NO_DEAD_STRIP,
preserving all other bytes, binding/weak/visibility flags. Non-ARM64 Mach-O,
ELF, TLS and custom/missing definitions retain previous refusal; no dependency bump.

Two standalone transactional tests, 33 focused encoding/reader/ZRMIR tests and
actual generated local/global/weak writer metadata test passed. Stock object
marked only linker-used static and relocated pointer root; the old mixed ZRust
fixture refused both such statics in its sole CGU. Rebuilt compiler from
`b80f48638adc4dc85c86c60356b3253331073269` passed. Strict native object audit
1/1 native, zero LLVM; exact stock retention flag set. Actual restricted-export
dead_strip link with both providers preserved linker-used roots and their
transitive function dependency, removed compiler-used and ordinary controls.
Strict real proc macro compiled 2/2 native CGUs with every LLVM counter zero,
registration symbol exported, pinned stock consumer expanded and ran both
stock and native macros with exact output. Native atomic-symbol cache/reuse
regression and all thirteen provider contracts also passed.

Same fresh pinned Tokio subset and flags, two low-priority jobs:

| Metric | Fixed-only variadic | Native Mach-O linker retention |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 59 | 63 |
| Native CGUs | 836 / 891 | 841 / 891 |
| LLVM compile requests | 55 | 50 |
| LLVM provider loads | 25 | 21 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 796 | 791 |
| Linker-kept static refusals | 5 | 0 |

Native CGU coverage 94.39% for this bounded subset, not whole-Rust parity.
Both accounting scripts passed, zero incomplete/orphan records. Verified
the actual retained native tokio_macros registration object independently
with llvm-readobj: N_SECT external, NoDeadStrip0x20. Wall15.12s, CPU27.23s,
maximum RSS519,241,728 bytes; single sample, no speed claim. Exact retained
log SHA-256 `ec2aaf605515d546accdf83fec06e726b1cf4c14dcef2bab6ae5a266afb89e54`,
codegen SHA-256 `7bc5474e90f8b8a6074387ffca8edf739f79cb20f1a5b11d16f23bb236e92ab5`.
Cross-platform CI remains pending.

## Native direct 128-bit enum tags and population count

A bounded frontend-only dump of bitflags 2.13.2 at the same CGU identifier
`bitflags.2981ed999d5d1e70-cgu.0` identified the sole blocker precisely: all
six original aggregate refusals construct `Option<u128>` or `Option<i128>`.
Both have size 32, alignment 16, direct unsigned 128-bit tag at offset 0
(None=0, Some=1) and 128-bit payload at offset 16. They are not niche tags or
unsupported direct aggregate calls. The native path stores the full two-word
128-bit direct tag, and when reading a direct tag into a scalar discriminant
of at most 64 bits, reads its low half (exact truncation). Wide niche tags and
pair ABI lowering are unchanged. Population count uses the sum of counts of
the two disjoint halves, signedness irrelevant. Other wide bit-count
intrinsics retain the existing refusal.

The old strict fixture refused `ctpop`; pinned stock fixture passed. Exact
fixture dump showed Some/None aggregates and subsequent discriminant read.
The first local run caught a missing intrinsic return edge, corrected before
the final rebuild. Final compiler at `ca56bb311af84296f7f715043e51b4bc67502cb3`
ran the strict fixture with 2/2 native CGUs, zero LLVM/cache requests, and
matched stock for both signed and unsigned payloads, high-half-only and
low-half-only bits, sign bit, all ones, zero and mixed patterns. All 14
provider contracts passed.

Same fresh pinned Tokio subset, original flags, two low-priority jobs:

| Metric | Native Mach-O retention | Direct wide tags + ctpop |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 63 | 64 |
| Native CGUs | 841 / 891 | 843 / 891 |
| LLVM compile requests | 50 | 48 |
| LLVM provider loads | 21 | 20 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 791 | 775 |
| Wide integer refusals | 21 | 7 |
| Wide ctpop refusals | 2 | 0 |

Bitflags' exact former fallback unit now compiles natively. Native coverage
94.61% refers only to this bounded workload, not whole-Rust parity. Both
accounting scripts passed, zero incomplete/orphan records. Wall 15.17s, CPU
26.88s, maximum RSS 517,783,552 bytes; single sample, no speed claim.
Exact retained log SHA-256
`b3b53c650b96cfae88347420063407de1b0c69ce33402f661e8f8b53425fd11d`,
codegen SHA-256
`2c82f10350187e4d62eaa2a61f0038f5b8984a4412b19959e19c0e370001d8ef`.
Cross-platform CI remains pending.

## Exact register-only Rust wide scalar pair arguments

The remaining three sole integer128 refusals were all related to
signal-hook-registry's `SigId { signal: i32, action: ActionId(u128) }`.
An exact frontend-only dump of signal-hook-registry 1.4.8 CGU
`signal_hook_registry.d077b26880b5d90a-cgu.0` confirms Rust FnAbi `pair`, size
32, align16, unsigned i128 at offset0 and signed i32 at offset16, neither
scalar with an extension attribute. An independently emitted stock signature
fixture shows Apple AArch64 passes the pair in x0/x1/w2, and after an odd
one-register prefix in x1/x2/w3 (following argument x4). Linux x86-64 stock
shows RDI/RSI/EDX, or RSI/RDX/ECX after RDI (following R8). Returning this
struct is already indirect (x8 on Darwin, RDI on Linux), not a three-register
result. No change to return lowering is required.

The gate selects only that exact Rust pair shape and verified target ABI,
ordinary direct calls and definitions, and only when all three GP slots fit.
AArch64 sret x8 is excluded, SysV's result pointer is counted. No spill,
other wide pair, indirect call, C ABI, or return classification is relaxed;
Linux ARM64 still refuses. Existing ZJIT GP ABI suffices without a dependency
change. Native macOS direct fixture and independently compiled stock/native
Rust object linkage in both directions passed, including odd prefix,
independent side arguments, high/low halves, signed low-width values and sret.
Stack spill and an unsigned narrow component control strictly refused and
mixed output matched stock. Strict positive 2/2 native, object 1/1 native,
all LLVM counters zero; all fifteen provider contracts pass locally. The
same interop script is included in Linux x86-64 and Apple AArch64 test targets;
Linux stock assembly is an oracle, actual native Linux runtime awaits CI.

Same pinned fresh Tokio subset, original flags, two low-priority jobs, tested
code `0b63ec864318d415499ba6bb5058335f8abb5b28` (source/tests unchanged after
rebase onto prior CI-only correction `b430702`):

| Metric | Direct wide tag + ctpop | Register-only Rust wide pair |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 64 | 65 |
| Native CGUs | 843 / 891 | 846 / 891 |
| LLVM compile requests | 48 | 45 |
| LLVM provider loads | 20 | 19 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 775 | 772 |
| Wide integer refusals | 7 | 4 |

All three exact former sole-refusal CGUs (signal-hook-registry unregister,
Tokio signal-enable closure and its Result::map call) now native; no sole
wide integer refusal remains. Both accounting scripts passed, zero incomplete
orphan records. Bounded native CGU coverage 94.95%, not whole-Rust parity.
Wall17.60s, CPU30.44s, maximum RSS520,486,912 bytes; single sample, no speed
claim. Exact retained log SHA-256
`babd709bb44cc2070549ea1247f6698149823955727b927e68bf29e240e3d9a5`,
codegen SHA-256
`3cab246ebb70320d51238bd096de4e26b8942a0a942b1d25ff65673c1a4b20ea`.
Cross-platform CI remains pending.

## Direct GP-only Apple AArch64 unnamed variadic stack arguments

The remaining 35 true C-variadic refusals were the eight sole-blocker CGUs
containing `fcntl`, `ioctl`, `open`/`openat`. Actual source sites promote the
unnamed integers or use pointers. Pinned stock Rust independently emitted a
call with three mixed named GP scalars and four unnamed signed/unsigned32,
unsigned64 and pointer values: stack stores at SP+0/8/16/24, named registers
unchanged, aligned 48-byte frame. Clang C va_list reads signed with LDRSW,
unsigned with LDR W, 64-bit/pointer with LDR X, advancing each by eight.
An explicit independent assembly adapter storing those slots and zeroing
unused X3..X7 matched stock's exact runtime checksum; eight named plus one
unnamed also passed. ZRMIR confirmed direct scalar `FnAbi`, conv C, variadic
and exact fixed_count, no extension attributes on tested integers/pointers.
The pinned ZJIT ordinary integer call already reserves all trailing GP slots
as eight-byte outgoing stack arguments and maintains 16-byte SP alignment.

The new gate permits only direct Mach-O ARM64 C calls: at most eight named
GP scalars, at most eight promoted unnamed GP scalars, each i32/u32/i64/u64
or default-address-space pointer, scalar/ignored return and no unusual
extension on true-vararg operands. After the exact fixed register prefix,
unused GP positions become zero and each actual unnamed operand occupies its
own eight-byte stack slot. No named stack shape is relaxed, no change to ZJIT
or object/ABI schema, and definitions, indirect calls, FP, aggregates, narrow
named or unpromoted unnamed types, spill and excess count still refuse.

The rebuilt compiler `360aabfcecaa329f72834c02c4378e7084116cd0` passed strict
actual libc `F_SETFD` on a process-owned pipe, 2/2 native and all LLVM counters
zero. Independent C va_list oracle for signed negative/unsigned high bits,
pointer and 64-bit values, odd prefix and all eight named arguments matched
stock. Native disassembly `_natural` emits STR X3/X4/X5/X6 to SP+0/8/16/24,
LDRSW for signed and LDR W for unsigned, clears only X3..X7 then BL to the
C callee; `_all_named` emits STR X9,[SP] after preserving eight named regs.
Both use 16-aligned frames. Eight negative controls (indirect true/fixed,
unnamed/named FP, named spill, aggregate, narrow named, extra cap) refuse
strictly and match stock under mixed mode. All 15 local provider contracts
passed. The exhaustive refusal report fixture now uses a true FP ellipsis
(still refused), preserving five occurrences/four distinct reasons and
exact original cast positions. Linux/other targets remain conservative;
no claim of new native variadic capability there.

Same fresh pinned Tokio subset, original flags, two low-priority jobs:

| Metric | Register-only wide pair | GP-only Darwin variadic extras |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 65 | 68 |
| Native CGUs | 846 / 891 | 854 / 891 |
| LLVM compile requests | 45 | 37 |
| LLVM provider loads | 19 | 16 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 772 | 737 |
| C-variadic refusals | 35 | 0 |

All eight former sole variadic units native. Both accounting scripts passed,
zero incomplete/orphan records. Coverage95.85% for this bounded subset, not
whole-Rust parity. Wall15.04s, CPU26.39s, maximum RSS517,292,032 bytes; single
sample, no speed claim. Exact retained log SHA-256
`250ec8286cdd4bf5af29bf45e58673008d1100e498bf8fd56af23ff365a2ac6c`,
codegen SHA-256
`73127fb941e932fbb9962bf15f055fd5d4b2e2223d79056a878ef16c6719b427`.
Cross-platform CI pending.

## Memory-only native byte SIMD splat

One exact sole SIMD-intrinsic fallback remains in mockall_derive CGU
`mockall_derive.b4bceb25c5957637-cgu.07`: two `simd_splat` calls in core's
`str::pattern::simd_contains` create local first/second `u8x16` probes. A
frontend-only direct intrinsic fixture confirms `Simd<u8,16>` repr.vector,
size16, align16, unsigned eight-bit element, 16 lanes, full byte value range.
No vector ABI crosses the fixture function boundary. The narrow lowering
checks that shape and exact scalar lane type, masks one byte, multiplies by
`0x0101010101010101` and writes identical 64-bit words at offsets0 and8. No
new ZJIT vector operation, vector call/parameter/return support or additional
shape is implied. Existing unsupported SIMD widths/lanes still refuse.

The old strict compiler reproduced only the named splat refusal. Stock and
rebuilt strict fixture `07a61311d3bf31e490082bb633c7799682940471` passed all
256 byte values, all 16 lanes and adjacent memory sentinels; 2/2 native CGUs,
all LLVM counters zero. Actual Apple ARM64 disassembly shows AND #0xff,
MUL by the replicated-byte constant, then two STR of the same word at offsets
0 and8 (memory-only operation). Separate local u16x8 splat refuses strict and
mixed runtime matches stock. All eighteen provider contracts pass locally.

Same fresh pinned Tokio subset, original flags, two low-priority jobs:

| Metric | GP-only Darwin ellipsis | Native local byte splat |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 68 | 68 |
| Native CGUs | 854 / 891 | 855 / 891 |
| LLVM compile requests | 37 | 36 |
| LLVM provider loads | 16 | 16 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 737 | 721 |
| SIMD intrinsic refusals | 205 | 189 |

Exact mockall_derive CGU07 now native. No sole SIMD intrinsic refusal remains;
remaining SIMD ABI and mixed units require distinct vector support. Both
accounting scripts pass, zero incomplete/orphan records. Coverage95.96%
for this bounded subset, not full Rust parity. Wall14.52s, CPU26.53s, maximum
RSS520,716,288 bytes; single sample, no speed claim. Exact retained log
SHA-256 `f512b43249b314299cd1d64b870c1861e1ac53d3911f8bd11e764685f020b595`,
codegen SHA-256 `700226b5c511609dabad9a2faaad9d7f91bbc73a71291c0be2374491a931efdb`.
Cross-platform native fixture CI pending.

## Packed Apple ARM64 named scalar stack ABI

ZJIT #107 merged as `500b922d15c62d23d6b408e393c36dd21da16cc0`
(all Linux/macOS/Windows tests passed on its exact PR head), with additive
argument metadata and unchanged legacy API. ZRust pins that exact commit and
package hash `zjit-0.4.0-thJb0V9YIwEjP0u-lT0Wh5bJVGyqitTAOvi8DlOcsz38`.
Only named direct scalars with matching natural size/alignment select the
metadata after the eight GP registers; bool plus signed/unsigned 8/16/32-bit
width and signedness are explicit. x8 sret is not a GP argument, indirect
call targets do not enter metadata, and promoted unnamed Darwin variadic
slots remain eight bytes. Unproven narrow casts/pairs and mixing a new packed
scalar with an unproven spilled cast/pair still refuse; no wider ABI claim.

Independent Clang C + pinned stock Rust oracle: old strict rejected; rebuilt
strict/auto 2/2 native CGUs, all LLVM service counters zero, native and explicit
LLVM executions agree with stock. Six adjacent signed/unsigned stack widths,
C↔Rust and indirect/sret calls, bool true/false, and a trailing aligned u64
passed. Mixed cast+narrow control refused strict (no LLVM), while auto used
1 native and 1 LLVM CGU and ran with stock parity. The previous Darwin C
variadic fixture and all eight negative controls passed unchanged.

Same fresh pinned Tokio subset (code commit
`3006af779d37f0449fef36e20797db38423e367f`, two jobs and original flags):

| Metric | Memory-only byte splat | Packed named stack |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 68 | 70 |
| Native CGUs | 855 / 891 | 858 / 891 |
| LLVM compile requests | 36 | 33 |
| LLVM provider loads | 16 | 14 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 721 | 714 |
| Packed named stack refusals | 7 | 0 |

All three prior sole syn units now native (syn cgu00/cgu07 of one invocation,
cgu12 of the other). Coverage 96.30% of the bounded CGUs, not full Rust parity.
Remaining 33 CGUs: non-scalar direct ABI 521 refusal occurrences (20 sole),
SIMD intrinsics 189, other 128-bit integer four; neither latter reason sole.
No incomplete or orphan details. Wall 17.23s, user24.53s/sys4.32s, max RSS
519,421,952 bytes, single sample/no speed claim. Exact retained log
SHA-256 `689096068fbae685a3ccb39dfbf020bf04e22ce6e2daaaf016a220817dd66da0`,
codegen SHA-256 `c8df2d389daa3e93b140d94b4eed63cbcbda513af77dabda226bd04f16bbad43`.
Cross-platform CI pending for this ZRust dependency/integration commit.

## Existing 128-bit vector ABI transport on Apple ARM64

Exact ZJIT #108 merged commit `448cd09dd13515ac76454102f88615574d8b3604`
was green on Linux/macOS/Windows with actual Apple ARM64 object/C oracle.
ZRust now pins its Zig package hash
`zjit-0.4.0-thJb0UGVIwEVhS4vnrhjXY0DE5HKKHaLabFcGxnCeu4h`.
Select only rustc's direct `repr.vector` layout with size16/align16, exact
full-bit 4×32 or 2×64 integer/float elements, direct C/Rust single-result
ABI and extension none. The actual lane primitive is retained and matched
against source/destination memory. Loads/stores are full typed Q vectors;
no GP reinterpretation or new vector operations. Pair/sret-vector signatures
or calls, other vector widths/lanes, and other targets remain unsupported.

Independent stock Rust and Clang `vector_size(16)` oracle confirms real
native vector parameters, returns, direct and indirect calls, each of
u32x4/u64x2/f32x4/f64x2, high-bit/wrapping integer values, ninth vector after
spilled f32 and independent GP argument. Old strict refused; rebuilt strict
and auto 2/2 native CGUs (zero LLVM services), explicit LLVM and stock runtime
parity. Negative u8x16 and vector+sret strict refuse, auto 1 native/1 LLVM
CGU and runtime parity. Previous packed and variadic contracts still pass.

Same fresh pinned Tokio subset, code commit
`73a4d75cd35e57a0061fe46ed6063257ba037ec1` (two jobs, original flags):

| Metric | Packed named stack | Existing vector ABI |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete codegen summaries | 84 | 84 |
| Fully native observed processes | 70 | 70 |
| Native CGUs | 858 / 891 | 858 / 891 |
| LLVM compile requests | 33 | 33 |
| LLVM provider loads | 14 | 14 |
| LLVM helper / inspection / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 714 | 598 |
| Direct non-scalar ABI refusals | 521 | 390 |
| SIMD intrinsic refusals | 189 | 204 |

No new complete CGU became native: 131 direct ABI refusals disappeared, and
more intrinsic refusals became observable. The direct ABI-only units went
20→17; 16 units now have multiple reasons. Remaining direct occurrences are
8-lane u8 (138), hashbrown NEON Group (106), 16-lane u8 (86), i8x16 masks
(14), u64x1 (13), u16x8 (8), i8x8 Simd (12), i8x16 Simd (7), i8x8 native
(6). Remaining intrinsic calls include eq70, splat57, or29, reduce_all28,
and7 and other primitives13. Next stages require 64-bit vector transport,
8/16-bit lanes and independent operation semantics. Do not add enum tags to
an existing exhaustive public Zig type without a compatibility design.

No incomplete/orphan details; coverage96.30% in this workload only. Wall15.21s,
user22.61s/sys4.09s, max RSS519,372,800 bytes (single sample/no speed claim).
Exact retained log SHA-256
`fbc3c0c752ef2d48e2cd2025606d22134fec1bc6ef8b3a7aa720edf1a5b3a689`,
codegen SHA-256 `d6d0c7b1417b185b7bce731b617e85b00c64d1c8a48dbd5db368de218d021d1c`.
Cross-platform CI pending for this ZRust vector integration.

### Opaque D/Q transport after merged ZJIT #109

Pinned exact ZJIT main merge `063af6f636450b51bd9febec63e118d06e49583c`.
Additive VReg-indexed shape metadata (no new legacy Type/Op enum/union tags)
carries four exact full-bit integer vector payloads on Apple ARM64:
D 8×8 and 1×64, Q 16×8 and 8×16, signed/unsigned through identical bits.
Only direct vector ABI for exact `repr.vector`, width, natural alignment and
primitive layout. ZRust marks parameters, returns, call arguments/results and
exact load/store carrier VRegs; ZJIT uses exact 8/16-byte memory and stack
boundaries. Existing four typed Q vectors remain unchanged. No operation
lowering added; indirect/pair function results containing opaque shape,
other lane counts/targets and unsupported ops retain fallback.

Independent stock Rust NEON types and Clang C vector ABI: identities both
directions including signed i8x8, high-bit lane values, indirect D1 calls
and mixed spilled f32/D/Q/f32 (separate GP), stock/strict/auto/LLVM parity.
Strict and auto 2/2 native CGUs, all LLVM work zero. Unsupported u16x4 and
vector+sret preserve strict refusal, auto fallback and stock parity.
Named-refusal fixture uses still unsupported `Simd<u16,4>` in both modes,
checks exact type and no raw placeholder; former u8x16 case now positive.

Same pinned fresh Tokio subset, code commit
`e658e37a3cf23c042b65c43c41446033fa01b611`, same two jobs/flags:

| Metric | Existing typed vector ABI | Opaque D/Q transport |
|---|---:|---:|
| Runtime tests passed | 149 | 149 |
| Complete summaries | 84 | 84 |
| Fully native observed processes | 70 | 70 |
| Native CGUs | 858 / 891 | 864 / 891 |
| LLVM compile requests | 33 | 27 |
| LLVM provider loads | 14 | 14 |
| LLVM helper / inspect / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 598 | 469 |
| Direct non-scalar vector ABI refusals | 390 | 0 |
| SIMD intrinsic refusals | 204 | 415 |

Six more complete CGUs native (96.97% of this subset, not a full compiler
claim). Remaining 27 LLVM units: 21 sole reasons (16 SIMD, 4 opaque+indirect/
pair function result, 1 int128), 6 multi-reason. Refusals: SIMD415 (splat120,
eq105, or50, reduce_all42, shuffle32, bitmask28, and8, extract7, ge6, lt6,
add4, shr3, shl2, cast1, xor1); opaque+indirect/pair result48; int1284;
NEON tbl1 and umaxp one each. No incomplete/orphan details. More SIMD
refusals now visible because direct ABI no longer masks them.
Wall15.15/user22.06/sys3.88s, maxRSS519,553,024 bytes (single sample).
Raw retained log 1,254,991 bytes SHA-256
`6a09230637d27826b4a3f1fe5e43c46a9690b4b5a23159574aec60a372cc7bd0`;
codegen SHA-256 `5e95d5a5643323d78873f26f3e2e68a919edceb404e40ea4645cc741d676d738`.
Hosted exact-head ZRust CI remains required.

### Integer SIMD splat/bitwise after merged ZJIT #110

Pinned exact ZJIT main merge `3e7bdc35a09be1d865b60e1623f78f1247d1f1b9`.
For the measured Apple ARM64 integer D/Q shapes (8×8, 1×64, 16×8,
8×16 plus existing typed 4×32/2×64), lower `simd_splat` and
`simd_and/or/xor` only with exact full-bit layout, natural alignment,
the same signed/unsigned primitive and lane count, and same-shape
operands/destination. Read both sources before storing; no operation
change in floating, wider/larger or other target forms. The former
cross-target memory-only unsigned u8x16 splat remains unchanged.
The independent stock Rust portable-SIMD fixture covers 8 concrete
signed/unsigned configurations, high-bit inputs and all intermediates,
sentinel memory, strict/auto 2/2 native zero LLVM, explicit LLVM parity.
Strict refuses `simd_eq` and still unsupported 4×16-bit D splat;
auto+stock parity. Previous vector C ABI oracle and all-byte memory
splat fixture still pass.

Same pinned fresh Tokio subset exact code
`89e97d95c9ea283b25c62294f504ce211e673043`:

| Metric | Opaque D/Q transport | Splat/bitwise |
|---|---:|---:|
| Tests passed | 149 | 149 |
| Complete summaries | 84 | 84 |
| Fully native processes | 70 | 70 |
| Native CGUs | 864 / 891 | 864 / 891 |
| LLVM compile requests | 27 | 27 |
| LLVM provider loads | 14 | 14 |
| LLVM helpers / inspect / version / cache | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| Total refusals | 469 | 332 |
| SIMD refusals | 415 | 278 |
| simd_splat | 120 | 28 |
| simd_or | 50 | 14 |
| simd_and | 8 | 0 |
| simd_xor | 1 | 0 |

137 refusal occurrences removed, no new wholly native unit. Remaining
27 LLVM units, same 21 sole / 6 mixed reasons. Next measured operations:
eq105, reduce_all42, shuffle32, bitmask28, splat28, or14, extract7,
ge6, lt6, add4, shr3, shl2, cast1. Other refusals: opaque+indirect/
pair function result48, int1284, tbl1/umaxp one each. No incomplete
or orphan details. Coverage remains 96.97% of this subset only.
Wall17.24/user24.99/sys4.45s, max RSS522,158,080 bytes (single sample,
other host load; no speed claim). Retained log 1,125,482 bytes SHA-256
`76ec9521044b0b16b504d5663f1a7075f12aa1b33535fa9c5679cf0c2474d188`;
codegen SHA-256 `44aa6dfb0e82fc2e84fe255579deb6914da8443e82352e4eaeda9b6606df3d12`.
Hosted exact-head ZRust regression required.

## Native minimum and maximum: every helper of Apple AArch64 is native

`fetch_max`/`fetch_min` of 8, 16, 32 and 64 bits, signed and unsigned, in all five orderings: the exclusive loop of
the other read-modify-writes with CMP and CSEL. A narrow operand is extended in the comparison (UXTB, UXTH, SXTB,
SXTH), since the helper ABI leaves the bits above it undefined, and a signed narrow old value is sign-extended first.
No operation is left for LLVM, so on this target `atomics_native.zig` now writes any helper object zjit asks for.

| `tests/run-pass/atomics.rs`, `ZRUST_BACKEND=zjit` | before | now |
|---|---:|---:|
| LLVM loads | 1 | 0 |
| helper objects LLVM writes | 1 | 0 |
| `ZRUST_BACKEND=zjit-debug` | refused | builds and runs |

Checks: `mise run test-native-atomic-encoding` (80 combinations of width, ordering and operation against the system
assembler's words), `atomic_minmax_leaf.rs` (81 pairs of edge values for each of the eight types, in every ordering),
and `zig build test-native-atomic-minmax`, which links the native object into a stock Rust program: 160,000 contended
updates that may lose none, bits above a narrow operand, and 256 release/acquire handoffs. As before, that is stress
and comparison, not a proof about the memory model.

## Native atomic helpers on Linux: every target of zjit

The helper object is native for every target zjit generates code for (`object_target.zig`), not only Apple AArch64:
x86-64 has an encoder of its own (`atomics_x64.zig`), and AArch64 Linux the words above in an ELF object. The reader of
the helpers that a cached or reused object calls knows ELF too, so Linux no longer loads LLVM for either.

| `tests/run-pass/atomics.rs`, `ZRUST_BACKEND=zjit`, Linux x86-64 | before | now |
|---|---:|---:|
| LLVM loads | 1 | 0 |
| helper objects LLVM writes | 1 | 0 |
| `ZRUST_BACKEND=zjit-debug` | refused | builds and runs |

Checks: on x86-64 `mise run test-native-atomic-encoding` runs all 364 sized helpers on 225 pairs of edge values, with
dirty bits above a narrow operand and guards beside the cell. LLVM's disassembler read every encoding back as the
intended instructions. The four contention fixtures and the symbol fixture now run on Linux x86-64 as well. An object
with every helper there is links for both Linux targets, with valid `.eh_frame` entries. The AArch64 one was not run:
there is no such CI host.
