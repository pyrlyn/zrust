---
status: in progress
priority: P1
complexity: 5
readiness: 20%
agent: OpenAI / Pickme
---

# T25. Own the complete native backend; retain rustc for semantic analysis

## Decision and boundary

Continue Track A, but replace the LLVM-backed code generation pipeline rather than reimplementing Rust's
frontend. ZRust should own machine-independent lowering and optimization, instruction selection, register
allocation, machine emission, object/relocation/unwind/debug emission, and the link orchestration that assembles
those outputs. Build on the existing Zig code and the existing `pyrlyn/zjit` dependency; do not start a second
engine or hand-copy upstream compiler code. Any required ZJIT capabilities belong in independent upstream PRs,
then in a dedicated pinned dependency bump. New dependencies need owner approval.

Rustc remains the source of truth for lexing, parsing, expansion (including proc macros), name resolution and
HIR, type and trait checking, exhaustiveness, borrow checking, const evaluation, drop elaboration, MIR transforms,
monomorphization and target-specific layouts/`FnAbi`. The shim remains responsible for translating those values,
rustc's crate metadata format and pinned driver/query API interoperation. Do not try to infer layout or reimplement
unsafe language semantics from ZRMIR type names. The initial boundary is fully analyzed, instantiated MIR plus
ABI and semantic metadata; later changes to that boundary must preserve the frontend's behavior and be justified
by a measured gain. Rustc's own executable may still contain/depend on LLVM, and the prebuilt sysroot may have
been produced with it. The goal is no LLVM code generation/link runtime in the ZRust-owned native pipeline, not
an LLVM-free upstream Rust distribution or a new frontend.

**Separate project:** physical compression/deduplication, packing/materialization and storage lifecycle of rustc
incremental graphs/query caches belong to Cargo Slim. T24's existing measurements are baseline evidence only.
T25 continues correct incremental compilation and backend identity/work-product integration; it does not rewrite
rustc's dependency graph or silently disable incremental compilation, move bytes outside the measured directory,
or strip debug information to meet a size target. Coordinate the toolchain/cache contract with Cargo Slim without
making either project depend on the other's delivery.

## Current state (origin/main `688bacc`, Dec 3)

- `shim/src/backend.rs::codegen_crate` reads `tcx.collect_and_partition_mono_items`, exports ZRMIR, honors rustc
  incremental work-product reuse, and `join_codegen` returns `CompiledModules`/`WorkProductMap`. `link` still calls
  `rustc_codegen_ssa::back::link` and its archive builder.
- `docs/ZRMIR.md` specifies v11 with canonical JSON for saved modules and a binary form for streamed modules.
  `shim/src/zrmir.rs` and `src/zrmir/schema.zig` are the versioned wire contract. Inputs contain per-CGU layouts,
  ABI, linkage, bodies, allocations and spans. Extend the schema and both encoders/decoders together when needed.
- `src/codegen/compile.zig::withZjit` and `src/codegen/zjit{.zig,/body.zig}` already implement native O0 object
  emission via ZJIT (Mach-O/ELF, AArch64/x86-64). `auto` falls back per entire CGU; strict `ZRUST_BACKEND=zjit`
  refuses optimized output. `docs/ZJIT.md` reports historical Tokio coverage 90.8% and 1,607 passing tests in
  mixed mode, not full-native correctness. Use `ZRUST_ZJIT_VERBOSE=2` to enumerate all refusals; refresh
  against the current pin, as coverage and refusal categories may have changed.
- `src/codegen_llvm.zig`, `src/codegen/llvm_library.zig`, LLVM-only helpers and `src/jit_main.zig` (LLVM ORC)
  remain separate. `build.zig` unconditionally discovers LLVM 22 and builds the LLVM library/JIT executable;
  lazy loading is not the same as a dependency-free build. Debug is currently line tables only, not complete
  local/type/inlined-frame debugging; the experimental JIT additionally has debugger, TLS and unwind gaps.
- `src/object_cache.zig` already has codegen object identity and cache behavior. Retain it, with complete
  compiler/target/options/pass-pipeline/version identity and cold/warm parity. `src/incremental.zig` and the
  shim keep rustc's own planning and invalidation correct; do not conflate their result reuse with Cargo Slim's
  storage representation.

## Phases and acceptance gates

Every phase is one or several narrowly scoped PRs. Keep `auto`/`llvm` reference behavior during migration and
require an explicitly selected strict native path to fail for unsupported input rather than approximate it or use
LLVM. Do not make the new backend default until its correctness gates are green. A failed phase must not silently
fall through to the next. First support macOS arm64 Mach-O and Linux x86-64 ELF, then Linux arm64, then other
existing supported target combinations through runnable CI. MSVC/COFF, Windows GNU, Wasm and other targets
are separate explicit capability gates, not implied by host-conditional compilation.

### N0. Baseline and precise ownership

- Capture the pinned toolchain, ZJIT revision, source SHAs, host/target, linker, lockfile, rustc flags and workload.
  Preserve the T24 storage data without claiming it predicts a native-backend saving. Record loaded libraries
  and current call sites that use LLVM for objects, helpers, optimization, JIT, and tests, plus rustc linking.
- Build `mise run ci`; run existing strict program suite, stock rustc and mixed mode. Build/run the documented
  pinned Tokio workload in mixed and strict mode, recording failure categories and number of executed tests.
- Make a capability table by architecture, object format, opt level, panic mode, crate type and emit type;
  unsupported cases must produce actionable explicit diagnostics. Add a negative CI check that native-strict
  cannot accidentally invoke LLVM (e.g. test with unavailable LLVM library, plus observable backend counters).
- **Exit**: test and refusal baseline recorded reproducibly and test harness distinguishes native vs fallback;
  no new backend implementation yet. Keep the pin unchanged between comparisons.

### N1. Native O0 semantic completeness and ABI contract

- Rank current `zjit_coverage.py` failures by units uniquely blocked, verify minimal fixtures first. Cover atomic
  widths/orderings/fences, unaligned/mixed `cast` and scalar-pair modes, integer/floating conversions, SIMD, live
  values on exceptional edges and native/TLS helpers as the current baseline demands. Follow Rust's target
  capabilities and reject unsupported operations; unsupported inline asm/target features need an explicit plan.
- Lower every MIR statement/terminator, allocation provenance/relocations, aggregate layout including niches,
  trait/vtable and closure calls, coroutine states, external/variadic calls, indirect/sret/pair pass modes, and
  Rust/C boundary attributes. Use exported `FnAbi`/layouts, not guessed register classes. Share normalization
  and ABI contracts across O0 and optimizers rather than duplicate MIR semantics.
- Test Rust calling C and C calling Rust in both directions, and stock-rustc object calling native object and
  vice versa (including generics, unwinding, panic=abort, TLS, variadics, zero-sized values, large aggregates,
  i128, float/vector register classes, alignment and stack probes). Retain independent object inspection.
- Replace LLVM-produced helpers only after their platform ABI and semantics are covered; use existing runtime
  helpers where correct and documented. Do not accidentally enable LLVM via helper generation.
- **Exit**: strict O0 executes all presently supported run-pass tests plus the pinned Tokio suite on both initial
  platforms; no fallback or LLVM-generated helper objects, clean diagnostic for every remaining unsupported case;
  no drop in current stock/mixed test coverage. Record tests executed, not merely compile-only success.

### N2. Native optimization pipeline

- Introduce a verified machine-independent SSA-like or equivalent IR within ZJIT, with stable typed CFG,
  memory effects, exceptional edges, source locations, explicit integer widths and target ABI constraints.
  Verify dominance/uses, CFG/phis, memory effects and ABI constraints after transformations. Share operation
  semantics with N1; keep deterministic output and reproduce optimizer failures from saved ZRMIR.
- Implement only evidence-led passes in isolation: constant folding and propagation, dead-code and CFG
  simplification, promotion of local slots, redundant load/store elimination with aliasing constraints,
  target-aware lowering and register allocation; follow with bounded inlining and loop optimizations when
  supported by measurements. Respect volatile, atomics, overflow/poison/validity, aliasing and panic/unwind;
  a pass must not introduce undefined behavior into a previously defined Rust program.
- Define native `-C opt-level=0,1,2,3,s,z` policies and size/latency budgets; do not relabel O0 as release.
  Code size levels must be measured; LTO/codegen-unit policy is its own late milestone, with explicit diagnostic
  until supported. `--emit=llvm-ir`/bitcode/LLVM-specific options remain compatibility-only in the migration,
  and are documented as unsupported in the final native-only mode rather than returning invented LLVM output.
- **Exit**: same semantic/differential matrix for each supported native optimization level, including release
  Tokio and representative compute workloads, reproducible code-size/runtime/compile-time measurements and
  per-pass tests; no LLVM fallback in native strict; optimization regressions tracked independently.

### N3. Object, linker and runtime interoperability

- Own platform-native sections, symbol visibility/linkage, weak definitions/COMDAT semantics, GOT/PLT/TLS
  relocations, PIC/PIE, archive members and linking inputs. Verify Mach-O and ELF against independent tools
  and the system linker, cross-crate static and dynamic linking, build scripts, proc macros, sysroot crates,
  incremental/no-incremental, panic runtime and third-party C libraries. Test linker diagnostics and flags.
- Export a versioned link manifest with crate types, native libs/search paths, dependency ordering, archives,
  metadata injection, rpath/install names, exports, startup/runtime objects and platform argument spelling.
  Use it first in an opt-in Zig link driver; compare final artifacts and behavior against rustc's existing
  `link_binary`/archive builder. Keep existing rustc metadata serialization so Cargo and the pinned compiler
  can load Rust dependencies, and continue delegating the actual native link to the platform's system linker.
  Owning orchestration does not require writing an independent platform linker from scratch.
- Preserve executable semantics (argv/env, self-launch, constructors/destructors, dynamic library resolution,
  codesign/inspection and file identities). AOT native is the priority: experimental JIT is not a shortcut to
  lower `target/` size or a substitute for native AOT. Either migrate JIT to ZJIT and verify its unwind/TLS/debug
  behavior or leave it as an explicitly legacy separate optional feature during the migration.
- **Exit**: real executable, test, rlib, dylib/cdylib, staticlib, proc macro and host/target use cases pass through
  the Zig-owned link orchestration on supported targets; run paths with Cargo and direct rustc-style CLI.

### N4. Debugging and unwinding

- Preserve current line tables, names, locations, backtraces, stepping and function/source breakpoints from
  the first new backend experiment. Extend ZRMIR and ZJIT with typed locals and location ranges, lexical scopes,
  source/inlining callsite metadata, register/stack locations and optimized-out semantics. Use native DWARF
  and (for MSVC support) CodeView/PDB as separate platform capabilities. Include frame/unwind information,
  CFI/LSDA or platform unwind/personality tables and correct landing-pad/register transitions.
- Test symbol and source breakpoints, stepping through functions and optimized code, variable inspection when
  available, panic/cleanup across mixed/native objects and threads, `panic=abort` and unwind, and a debugger
  after incremental edits. Inspect native objects with independent readers; prove `-C debuginfo=1/2` behavior
  rather than quietly collapsing full requested debug info into line tables. Existing backend lacks variables,
  types and separate MIR-inlined frames; this phase adds those capabilities, not falsely claims baseline parity.
- **Exit**: scripts/fixtures and at least one documented real LLDB/GDB run on supported targets; no lost supported
  debug capability at intermediate milestones, full requested debug features required for default switch.

### N5. Retire the LLVM-dependent owned path

- Add an opt-in native-only build configuration that neither discovers nor links external LLVM 22, omits
  the LLVM dylib and old LLVM JIT/helper binaries, and works with only the pinned rustc frontend/toolchain,
  ZJIT and normal target system linker. CI must build and execute the native pipeline without external LLVM;
  optional LLVM-based inspection/oracle tests belong in a separate reference job, not native-only prerequisites.
- Verify that no LLVM codegen provider loads during native-only O0 or optimized compilation and that no
  object/helper was generated by LLVM. Check dynamic dependencies, explicit counters and negative tests.
  Distinguish the prebuilt upstream rustc/sysroot from ZRust-owned code and the installed LLVM toolchain.
- Measure AOT/optimized CPU/wall time, runtime throughput, executable/object/debug sizes, target's logical and
  allocated bytes, peak RSS, cold/warm cache and rebuild parity. Incremental reuse remains enabled; record
  separate runs with Cargo Slim only after its implementation is independently validated. Keep comparison
  conditions and debug fidelity identical, and state unresolved tradeoffs. No fixed 200 MB promise from this PR.
- **Exit**: no fallback needed for supported configurations, correctness/debug/ABI gates passed, policy decision
  on unsupported legacy flags and targets documented, native-only CI real execution green. Switch default in
  a separate reviewed PR; retain opt-in reference/rollback until user approves retirement of LLVM provider.

## Shared verification contract

- `mise run ci` on pinned tools; differential results compare stock rustc, existing LLVM and native-strict where
  the input is defined, with exit status, stdout/stderr and runtime assertions. Include compiler/UI subset,
  minimized regression fixtures and cross-language ABI tests; track pass/fail/skip and refused CGUs separately.
- Reuse real Tokio baseline plus serde, regex, ripgrep, small ABI-heavy and debug-heavy fixtures. Every benchmark
  configuration validates output each iteration. Time measurements compare at least three interleaved runs
  (same toolchain, lockfile, flags, load, roots and hardware; report CPU/wall/peak RSS); separate compile and run.
- Test equivalent compiler outputs after clean build, incremental edit/revert, toolchain/target/flag/backend
  identity changes, and multiple independent Cargo targets; native algorithm changes cannot reuse stale objects.
  Ownership of generic persistent-storage optimization is Cargo Slim, and debug data must remain reachable.
- Do not modify the existing producer/consumer contract without bumping schema/backend identity and furnishing
  JSON/binary round-trip and failure fixtures. No new unsupported-path silent success, no deleting live build
  artifacts, no main pushes or merges by agents.

## Immediately actionable first implementation slice

1. Record the pinned-source refusal and provider inventory (N0); extend an existing test with an observable
   assertion that strict native compilation never invokes the LLVM provider or helper generation. Use a small
   fixture before scheduling a real workload; avoid heavy repeated builds in a shared workstation.
2. Select the first N1 blocker only from a fresh full-refusal histogram; if the pinned ZJIT already supplies the
   operation, add the minimal lowering fixture in ZRust. If not, propose an upstream ZJIT capability and tests
   before changing the pin. Do not combine it with a blanket version bump or the Cargo Slim work.
3. Obtain native-only O0 parity before choosing an optimizer pipeline or implementing a new link manifest.

### First N0 implementation

The refusal inventory now counts compilation observations rather than merging identical CGU names across
concatenated logs, excludes incomplete sequences from fix projections, and provides `--require-full-refusals`
to reject untrustworthy level-2 inventories. `mise run test-zjit-coverage` runs focused fixture tests without
compiling Rust or Zig. This is not the native-only provider gate: direct LLVM and cached/reused units can be
absent from the verbose log. Provider/helper accounting and a fresh real-workload inventory remain N0 work.

### Provider service audit

An opt-in per-process accounting implementation now records native objects, object-cache hits, LLVM load
attempts, direct/fallback/optimized compile requests, atomic helper generation, helper inspection and version
requests. The versioned summary plus `mise run backend-audit -- --require-native` rejects failed, cached,
check-only, partial or LLVM-dependent reported invocations. `mise run test-backend-audit` tests counters and
log validation without building ZRust. The full CI suite now also has positive/negative missing-LLVM audit
fixtures and an atomic helper accounting assertion; these need an actual compiler build. A cold full compiler
integration run, real strict/mixed/optimized
fixture comparison and fresh Tokio refusal/provider inventory remain required before claiming N0 complete.

### Static source inventory before the first fresh workload

Do not reuse the T21 Tokios's refusal counts as current measurements. Source inspection at `a2403b2` shows
several historical blockers changed since the T21 table in `docs/BENCH_TOKIO.md`. The current routes to test:

| Historical blocker | Current source evidence / next check |
|---|---|
| Atomic intrinsics (449 sole-blocked units in T21) | `Body.lowerAtomic` now handles supported forms through LLVM-generated helper objects; `atomics.rs` is strict and `atomic-helpers.sh` checks the helper. Audit the provider, not just fallback counts. Native atomic instruction/helper generation is a separate substantial N1 task. |
| Odd-sized mixed `cast` pass modes (270 sole-blocked) | `Body` has `fromCast` / `toCast`; `tests/zjit-refusals/odd_sizes_mixed.rs` checks both crossing directions. Recount remaining ABI refusals. |
| Saturating add/sub, `raw_eq`, `arith_offset` | Present in `Body.lowerIntrinsic`'s enum and lowering. Historical counts do not prove current refusal. |
| `bswap` (6 sole-blocked in T21) | Not in the current intrinsic dispatch; `tests/zjit-refusals/many.rs` explicitly exercises `swap_bytes` as a refusal. Candidate small N1 slice: integer-width byte permutation using existing native integer ops, plus signed/unsigned and wide-value differential tests; measure fresh refusal impact first. |
| Casts involving float and 128-bit integer | `wide_cast.rs` is an explicit strict refusal; do not approximate Rust saturating float-to-int or correctly rounded int-to-float semantics. |
| Registers live into a landing pad, SIMD, ISA-specific intrinsics | Require capability checks in ZJIT and careful contracts/target tests, not a blanket pin bump or unsafe codegen approximation. |

`mise run bench-backend-audit` provides six small strict/mixed/optimized/atomic fixtures compared with pinned
stock rustc. It is a prerequisite to a new real-workload provider/refusal histogram, not a substitute for it.

For the real-workload follow-up, use a fresh detached scratch checkout of Tokio at the pinned revision
`0dfdc6ac20029a0c0271626379504318d4f1c7f2`; preserve and record the exact dependency lockfile (do not resolve
new dependencies during the benchmark). First run the small matrix above. Then record the command, toolchain,
source/lockfile/binary hashes and full log for one bounded diagnostic build (not a timing comparison):

```sh
# TOKIO and TARGET denote separate scratch directories; TARGET must not exist.
cd "$TOKIO"
unset ZRUST_OBJECT_CACHE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR RUSTC_WRAPPER RUSTC_WORKSPACE_WRAPPER
export CARGO_TARGET_DIR="$TARGET" CARGO_INCREMENTAL=1 CARGO_BUILD_JOBS=2 CARGO_TERM_COLOR=never
export RUSTC="$ZRUST/zig-out/bin/zrust-rustc" ZRUST_CODEGEN_THREADS=2
export ZRUST_BACKEND=auto ZRUST_BACKEND_AUDIT=1 ZRUST_ZJIT_VERBOSE=2
nice -n 15 cargo +nightly-2026-11-24 test --offline --locked -vv -p tokio --features full --lib --tests --no-run > build.log 2>&1
# Only after recording the Cargo status and complete log:
cd "$ZRUST"
mise run backend-audit < "$TOKIO/build.log"
mise run zjit-coverage -- --json --require-full-refusals < "$TOKIO/build.log"
```

This is a cold diagnostic despite enabling incremental compilation. The audit denominator must be the provider
accounting, including optimized/direct LLVM units and cache requests, not the narrower refusal histogram. Retain
and report the failed build/reasons if it stops; compile-only success is not runtime parity. Run the same test
selection for stock and mixed backends, then a separate strict attempt and optimized profile only after the cold
mixed baseline is validated and there is enough workstation time and disk; do not run competing heavy builds.

### Measured first baseline and native implementation

[Dec 3 diagnostic baseline](../../docs/perf/2026-12-t25-native-baseline.md): the six direct fixture contracts
passed against pinned stock rustc; the scoped real Tokio sync subset ran 149/149 tests with 824 native of 891
CGUs (67 LLVM compile requests), 31 LLVM-generated helper objects and 47 provider loads. The new native
`bswap` lowering passed a strict signed/unsigned/128-bit differential fixture with zero LLVM requests and
removed four refusal occurrences; the identical fresh Tokio subset still passed 149/149, with 825 native CGUs
and 66 LLVM compile requests. Native helper and optimized backend work remain separate; full-workload and
cross-platform verification are not claimed.

### Native leaf atomic helper service (Apple AArch64)

The native atomic migration begins with a source- and measurement-backed homogeneous helper set: aligned
8/16/32/64-bit loads and stores (including pointers and volatile operations), legal hardware and compiler fences,
unchanged 64-bit C helper ABI, weak-hidden Mach-O symbols and frameless compact unwind. `atomics_a64.zig` encodes
baseline Armv8 instructions; `atomics_native.zig` uses ZJIT's relocatable object writer. Unsupported operations,
other targets and mixed sets retain the existing whole-object LLVM path; native errors cannot silently fall back.

Focused encoding/selection and object-writer tests passed. The new strict leaf fixture executes exactly like stock
rustc with zero LLVM provider calls, whereas the previous binary generated one LLVM helper object. The same
Tokio sync subset again passed 149/149 tests; LLVM helper requests fell 31→24 and provider loads 47→44 with
unchanged CGU counts. See [the measured report](../../docs/perf/2026-12-t25-native-baseline.md).

Next: establish an explicit native RMW/CAS contract (including successful/failed compare-exchange orderings,
weak/strong semantics, zero extension, signed/unsigned min/max, alignment, and contention). Prefer an isolated
baseline Armv8 LL/SC or verified ZJIT native atomic primitive, avoiding CPU-feature-dependent LSE unless gated.
Add real cross-thread handoff and contention tests and retained helper/cache inspection coverage before expanding
selection. Existing LLVM inspection and cache identity remain separate N1/N5 blockers; do not claim them removed.

### Native fetch-add/sub RMW slice (Apple AArch64)

The next measured increment adds wrapping 8/16/32/64-bit fetch-add/sub using the existing atomic C helper ABI.
The baseline Armv8 LL/SC loop uses LDXR or LDAXR according to acquire semantics and STXR or STLXR according
to release semantics: relaxed/relaxed, acquire/relaxed, relaxed/release, acquire/release, acquire/release for
Relaxed, Acquire, Release, AcqRel, SeqCst respectively. Retry only failed exclusive stores; return the old
zero-extended loaded bits, preserve natural width truncation and signed caller semantics. Independent LLVM
assembler encodings and baseline Armv8 compiler lowering confirm the sequence/order pairs. No optional LSE,
stack, calls or callee-saved registers; ZJIT emits a 24-byte frameless function and compact unwind entry.

All eight provider fixture contracts passed; the new strict signed/unsigned RMW fixture removed its LLVM
helper/load and matched stock rustc. A standalone native object linked into a *stock* threaded harness passed
80,000 contended add/sub operations (each old value unique) and 256 native/stock acquire-release handoffs.
Same fresh Tokio selection: 149/149 runtime tests, helper requests 24→13, loads 44→37, fully native processes
40→47/84, unchanged 825 native CGUs. This is stress/differential evidence, not a formal memory-model proof.

### Native CAS slice (Apple AArch64)

The pinned nightly's `core/src/sync/atomic.rs::atomic_compare_exchange{,_weak}` actually enumerates all 15
combinations of five success orders with failure Relaxed, Acquire or SeqCst, including failure stronger than
success. Reject release/acq-rel failure, not the legal stronger pairs. A conservative success promotion
when needed is preferable to weakening failure semantics: acquire exclusive load if either order needs acquire;
release exclusive store if success needs release, and promote to the acquire/release SC pair when failure is
SeqCst. Baseline LLVM's Armv8 strong SC CAS uses LDAXR, compare, STLXR retry and CLREX on mismatch. Verify
this mapping for all 15 combinations against pinned stock Rust/independent assembler before enabling it.

Keep the existing helper ABI X0 address, X1 expected, X2 replacement, X0 old value. For narrow compares,
normalize expected to 8/16/32 bits before comparing the zero-extended exclusive load; otherwise a negative
expected value's upper sign bits falsely mismatch. On observed-value mismatch: CLREX and return that old
value, without a store. On store-exclusive failure: retry from the load. Weak may act strong, as the existing
wrapper infers success by old==expected and cannot represent a spurious failure with the same old value. Do
not add a failure flag or alter helper-name ABI in this slice. Validate branch displacements, register alias
constraints, target width/sign, pointer CAS, weak/strong results, and compact unwind. Tests must include both
success and mismatch for the legal pairs, old-value uniqueness/retry under contention and native/stock
release/acquire handoff; retain the whole-set LLVM fallback until the separate implementation and CI pass.
The narrow native implementation now emits a nine-instruction exclusive loop for both strong and weak
helpers. Independent llvm-mc encodings confirm the extended-register comparisons (UXTB/UXTH),
branch offsets, CLREX and retry. The focused encoding suite checks 120 combinations of width,
success/failure ordering and strong/weak kind, including rejection of invalid failure orders; the
standalone Mach-O test checks symbol names and all 36 code bytes. All eight encoding tests and the
standalone writer test passed locally. The pinned stock Rust fixture (all legal order pairs, signed
and unsigned widths, pointer CAS) and rebuilt strict ZRust both passed with identical output,
2/2 native CGUs and zero LLVM requests. All nine provider fixtures passed. The direct
contention/handoff harness linked the generated native-only object into stock Rust and passed
40k strong + 40k weak updates, exact old values, upper ABI bits, and 128 each success-release
and mismatch-acquire handoffs. Fresh Tokio: 149/149, helper requests 13→11, LLVM loads 37→36,
native-only observed processes 47→48/84, unchanged 825/891 native CGUs. Full cross-platform CI
remains pending. The whole-set fallback still applies.
Other RMWs (exchange, bitwise, signed/unsigned min/max and NAND) and native helper-object inspection
remain separate work.

### Native exchange and bitwise RMW slice (Apple AArch64)

The retained CAS-stage Tokio helper objects show eleven helper sets still requiring at least
one unsupported operation. Their symbols use exchange and/or AND/OR/XOR, in addition to
already-native operations; no signed/unsigned min/max symbols were observed in those sets.
Thus exchange and bitwise RMW are the next bounded set (including NAND), while min/max,
other targets, and helper-object inspection remain separate.

Reuse the existing exclusive loop and ABI: X0 address, X1 operand, X2 old (zero-extended
for sub-word loads), X3 new, W4 status, old value returned X0. MOV selects exchange; AND,
ORR, EOR select bitwise ops; NAND is AND then MVN, with one extra instruction and corrected
retry displacement. Narrow stores take their low bits; no sign-sensitive interpretation
is required. The same acquire/load and release/store pair mapping as add/sub applies.
Independent llvm-mc confirmed the operation words. The 100-combination
(width × order × operation) encoding matrix and fallback checks passed (9 tests total),
as did the standalone writer and full 28-byte NAND object-code expectation.
The pinned stock fixture passed all widths, signed/narrow bit patterns, all memory orders
and pointer exchange; the previous ZRust binary also ran it with two native CGUs but one
LLVM load and helper-generation request. The rebuilt ZRust ran the strict fixture with exact pinned stock parity, two native CGUs
and zero LLVM requests. The stock direct contention harness linked the native-only helper
object and passed 40k exchanges, 40k NANDs, 96 concurrent independent bit updates, raw
upper-bit truncation and 256 memory-order handoffs. All ten provider contracts passed.
The fresh same Tokio subset ran 149/149 tests; helper requests 11→0 (31→0 across native
helper increments), LLVM loads 36→32, native-only processes 48→52/84; CGU coverage remained
825/891 (66 LLVM compilation). The whole-set fallback remains for min/max and other
targets, as does LLVM helper-object inspection in warm/reuse workflows. Full CI remains pending.

### Native helper-symbol inspection for reused Mach-O objects

An actual strict bitwise fixture compiled cold/warm/edit/revert with -Cincremental: cold,
edit and revert used two native units with zero LLVM, but exact warm reuse used one
native allocator unit and requested LLVM once for helper-symbol inspection/load. A
separate native-only ZRMIR object-cache hit similarly requested inspection (in
addition to LLVM cache identity/version). These are real provider calls, not inferred
from a static source search.

The bounded inspector handles thin little-endian ARM64 MH_OBJECT symbol tables, using
std.macho sizes/constants, checked load-command and symbol/string ranges, terminated
names, and an all-or-nothing helper set. Unsupported formats and empty or absent symbol
tables retain the existing LLVM reader. The read-only preflight reads only the header
for unsupported files, caps native inspection at 64 MiB and rejects malformed recognized
tables rather than silently dropping a required helper. Both definitions and references
are scanned; the same exact helper-name parser is used as before. No object/cache format
changes, no data deletion, and no claim of LLVM cache identity removal.

The initial rebuilt inspector passed actual incremental cold/warm/edit/revert and cache
fixture: warm incremental inspection/load 1→0, all outputs ran; cache hit inspection 1→0
while version/load remained 1. Exact same old/new cached CGU and regenerated helper bytes
matched. Retained older LLVM and native futures-executor helper objects yielded identical
regenerated 130-symbol union and bytes, both zero LLVM requests. Malformed truncated
Mach-O returned failure instead of a partial set. The subsequent header-only preflight
refinement and empty-table fallback passed 31 focused tests (including file inspection
and no registry mutation); the final full compiler rebuild and end-to-end
`test-native-atomic-symbols` passed again, including byte-identical cold/warm cache
and legacy/native helper-object parity. A fresh warm/edit Tokio audit is pending
shared-machine scheduling.

### Strict native object-cache identity

The warm cache fixture still observed an LLVM version and provider-load request solely
because all cache salts included the dynamic LLVM half. Explicit `ZRUST_BACKEND=zjit`
cannot fall back for a CGU: unsupported inputs fail, and optimized/non-object inputs are
rejected. Atomic helper objects are regenerated separately, not cached as CGUs. The
native machine code and helper-call ABI are both covered by the executable bytes.
Thus a new versioned strict-native salt domain covers executable bytes, output kind
(including obj+helpers) and module bytes, and is distinct from every mixed/LLVM/old
strict domain. Mixed/LLVM salt algorithm and entry layout do not change. Old strict
keys miss safely; no cache migrations, deletions or shared-directory changes.

Where a fetched strict object still needs unavailable LLVM inspection (for example,
ELF with helper capability enabled), rejecting the hit and recompiling preserves
cold-build behavior; malformed/unreadable helper recovery is also a strict miss.
Mixed/LLVM inspection behavior is unchanged. The rustc incremental identity
continues to hash the LLVM half's bytes conservatively, without loading it.

All 12 object-cache Zig tests passed, including strict-vs-mixed/old-strict namespace,
executable rebuild, output/helper capability and module invalidation, and rejected
hit accounting. Added CI/end-to-end cases for a lone executable with no LLVM library,
native helper cache hit with that lone executable, and a cached auto-fallback CGU
that explicit strict must refuse. Updated the existing unsupported helper contract
to retain LLVM helper generation but not LLVM version. Full local rebuild and all four targeted provider cases passed:
`test-native-cache-lone`, `test-cache-provider-segregation`, `test-native-atomic-symbols`,
and `test-helpers`. The exact same bitwise ZRMIR compiled and fetched from a scratch
cache using a copy of codegen with no LLVM half; cold native=1 and warm cache=1,
both zero LLVM service requests, byte-identical CGU/helper to the original old-cache
baseline. No change to mixed/LLVM cache identity or the whole-backend fallback.

### Native ptr_mask lowering

Fresh bitwise-stage Tokio reported two `ptr_mask` refusals in two CGUs, one a sole
blocker (the std rwlock queue read_unlock closure in tokio itself; the other is in
proptest). This is a smaller narrow native lowering than a target-specific instruction
barrier. The pinned core intrinsic signature is `ptr_mask<T>(*const T, usize) -> *const T`;
`ptr::mask` for mutable or const thin pointers masks the address while retaining
provenance. ZJIT represents supported pointers as full 64-bit general-purpose values,
so lowering is an ordinary pointer-width AND and write to a pointer-typed result,
with explicit thin pointer and unsigned pointer-width mask validation; non-default address
spaces remain refused. No dereference,
alignment assertion, metadata or integer-address exposure is introduced by lowering.

The dedicated fixture iterates all low four tag bits inside a 16-byte aligned
allocation, recovers and dereferences through the original provenance, compares all-one,
zero, alternating and high-bit masks as addresses (never dereferencing invalid masks),
and verifies a recovered pointer can write the original allocation. Both const and
mutable pointer APIs are exercised. Pinned stock Rust ran it successfully; optimized
stock ARM64 assembly is AND X0,X0,X1 / RET, independently confirmed by llvm-mc
(0x8a010000, 0xd65f03c0). The previous mixed ZRust ran the fixture with 1 native and
1 LLVM CGU; precisely two refusals, both ptr_mask. Added strict provider contract.
The rebuilt strict fixture passed with two native CGUs and zero LLVM requests;
all eleven provider contracts passed, exact runtime parity with pinned stock.
Actual native disassembly of both const and mutable core mask functions confirmed
AND X0,X0,X1 (0x8a010000) and RET.
Fresh same pinned Tokio subset: 149/149, native CGUs 825→826/891, LLVM compiles
66→65, ptr_mask refusals 2→0 (823→821 total); no change to helper/inspection/version
requests (all zero), LLVM loads 32 or fully native processes 52/84. Full CI pending. ISB remains separate
because it needs a target-specific side-effecting instruction/barrier contract.

### Native AArch64 ISB SY

The ptr_mask-stage refusal inventory records six `llvm.aarch64.isb` refusals in six
CGUs, five sole blockers. Pinned stdarch passes one literal i32 SY=15 argument;
ISB is an instruction synchronization barrier, not a DMB or no-op. The pinned
ZJIT v0.4 assembler has the correct ISA encoding but its IR has no side-effecting
ISB operation. The narrow implementation therefore keeps an actual `ISB SY; RET`
leaf local to each CGU, with a frameless unwind entry and an opaque, side-effecting
call in the ZJIT IR (DCE retains calls, LICM treats them as fixed, GVN invalidates
memory across them). It is not an external runtime or atomic helper; no extra
helper object is needed. A synthetic name that collides with a source or existing
object symbol makes the native unit refuse; the helper is defined only once per
unit. Restrict to AArch64, literal 32-bit SY=15, zero-sized result and a return
edge. Other immediates, dynamic arguments and architectures remain on existing
refusal/fallback path.

Independent llvm-mc confirmed instruction words 0xd5033fdf, 0xd65f03c0.
Focused object tests are prepared for both Mach-O and ELF, verify local binding,
real ZJIT caller relocation to the leaf despite unused call result, exact bytes
and compact-unwind or .eh_frame. The strict AArch64 fixture calls the standard
library barrier before continuing ordinary arithmetic, no code or privileged
state modification. Additional end-to-end check inspects the actual ZRMIR
literal, real local symbol, relocation and unwind (with LLVM tools as independent
reader), rejects an altered non-SY immediate and source symbol collision, and
checks mixed fallback preserves the user's colliding function. Full local build passed; pinned stock fixture and optimized stock assembly
passed, old mixed fixture used 1/2 native CGUs and only one ISB refusal.
Rebuilt strict fixture passed exact stock runtime, 2/2 native, no LLVM requests.
Actual Mach-O/ELF independent writer/relocation tests and full
`test-native-isb` passed, including non-SY refusal and collision mixed fallback.
All twelve provider contracts passed. Same fresh pinned Tokio subset:
149/149, native CGUs 826→831/891, LLVM compilation 65→60, native-only observed
processes 52→55/84, provider loads 32→29, ISB refusals 6→0, total 821→815.
All helper/inspection/version/cache counters stayed zero. Cross-platform CI
remains pending.

### Fixed-only direct Darwin C variadic call

The ISB-stage full inventory has 60 remaining LLVM units: direct non-scalar ABI
33 units/18 sole (observed sole types are vector/NEON Group, not ordinary scalar
casts), C variadic 16/13 sole, integer 128 bits 8/4 sole, linker-kept static 5/5
(proc-macro registrations), packed narrow Apple stack 3/3, simd intrinsics 12/1,
ctpop u128 1/0. These categories overlap; the sole counts do not imply eliminating
all second-stage refusals. The narrow next ABI opportunity is **only** a direct C
variadic declaration called with zero unnamed arguments on Apple AArch64.

Five exact sole-refusal units (quote/proc-macro2/libc build scripts, tempfile and
predicates) each call `libc::fcntl(fd, F_GETFD)` in pinned std
`sys/fs/unix.rs::debug_assert_fd_is_open`. Retained LLVM-produced build script
disassembly confirmed w0 fd, w1=1 and BL to the linked fcntl stub. Independent
pinned stock Rust stdin-to-assembly test: fixed-only fcntl emits MOV W1,#1 and
branch; one extra argument emits an aligned stack frame, STR X1,[SP],
MOV W1,#2 and BL. Thus blindly dropping the variadic refusal would be wrong on
Darwin; the unnamed-argument stack convention is separate from normal GP calls.

The shim already records `FnAbi.c_variadic`, `fixed_count`, and per-call argument
ABI (including any extras). The narrow gate is in ordinary direct call lowering
only: Apple AArch64, C convention, `fixed_count == args.len`, <=8 named GP
register args (direct scalar 32/64-bit integer or default-space pointer), direct
scalar or ignored result. No variadic definitions, indirect calls, additional
arguments, FP/aggregate/stack passing, or non-Darwin hosts are selected. Existing
normal argument/result validation remains. Other variadic calls preserve the
existing refusal and fallback exactly.

Prepared strict fixture exercises fcntl(F_GETFD) on newly created process-local
pipe descriptors. Independent tiny C oracle checks mixed i32/u64/pointer fixed
arguments and u64 return, plus genuine extra argument read using C va_list;
indirect fixed-only and nonempty vararg calls must still strictly refuse and
mixed mode match stock. Full compiler rebuild passed. Old mixed fixture ran with one native and one LLVM
CGU and exactly two variadic refusals; the strict rebuilt fixture ran with both
CGUs native, zero LLVM requests and exact stock runtime. The independent C oracle
passed mixed-width/pointer fixed call and strict refusal of real extra/indirect
calls, with mixed runtime matching pinned stock for each control. All thirteen
provider contracts passed. Fresh same Tokio subset: 149/149, native CGUs
831→836/891, LLVM compilation60→55, native-only observed processes55→59/84,
LLVM loads29→25, C variadic refusals54→35, total815→796. Helper/inspection/version/
cache remained zero. Cross-platform CI remains pending.

### Native Mach-O linker-kept statics

Five remaining sole-blocker CGUs are proc-macro registration statics
(futures-macro, tokio-macros, pin-project-internal, async-stream-impl,
mockall_derive). Actual retained LLVM tokio_macros Mach-O object reports
external N_SECT registration symbol and n_desc=0x20 NoDeadStrip. ZJIT's pinned
writer already emits MH_SUBSECTIONS_VIA_SYMBOLS but not per-symbol retention.
Do not approximate it as global/weak linkage or an entire retained section.

The bounded Apple ARM64 Mach-O path collects source `used(linker)` static names
only after successful ordinary definition, then applies N_NO_DEAD_STRIP to
the generated object's exact prefixed, defined N_SECT entries. Reuse the
checked Mach-O symbol-table parser from atomic inspection, validate every
symbol string index, required subsection flag, segment section ordinals and
selected symbol values; reject malformed, unsupported, missing, undefined
or duplicate names before any writes. Only OR the n_desc retention bit,
preserving every other byte/flag. TLS, custom sections, undefined definitions,
ELF and non-ARM64 Mach-O retain conservative refusal. No dependency bump.

Synthetic transactional tests and generated object tests passed, including
local/global/weak flags and untouched ordinary symbols; all 33 focused
atomic/reader/ZRMIR tests passed after refactoring the shared parser.
Pinned stock object marks only linker-used statics; actual dead_strip link
with restricted exports retains linker static and transitive function pointer,
drops compiler-used/ordinary controls. Stock proc macro + consumer ran.
Previous mixed compiler refused both linker-used statics in the fixture's sole
CGU. Full local compiler rebuild passed. Strict native object (one native CGU, zero
LLVM) and stock object have exactly the same linker-retained symbol set,
ordinary/ compiler-used controls removed by real dead_strip, and transitive
relocated function retained. Strict real proc macro compiled 2/2 native with
zero LLVM; pinned stock consumer loaded both stock/native dylibs and produced
identical expected output. Re-ran native atomic-symbol cache/reuse test and
all 13 provider contracts; passed. Fresh same pinned Tokio subset:
149/149, native CGUs 836→841/891, LLVM compilation55→50, native-only processes
59→63/84, LLVM loads25→21, linker-kept refusals5→0, total796→791. No helper/
inspection/version/cache requests. Actual retained tokio_macros object confirms
NoDeadStrip0x20 on the native registration symbol; cross-platform CI pending.

### Direct 128-bit tags and population count

Exact frontend-only bitflags dump confirmed type 161 `Option<u128>` and
181 `Option<i128>` are size32/align16, direct unsigned 128-bit tags at offset
0 and payloads at offset16. Their six sole aggregate refusals enter
`setDiscriminant` after writing the payload. Store both tag halves; direct
scalar result <=64 reads the low half, matching resize/truncation semantics.
Wide niche tags, wide discriminant result and direct pair ABI remain refused.
`ctpop` of either signedness adds each existing 64-bit popcount. Other wide
bit-count intrinsics remain refused. Stock and rebuilt strict fixture passed,
2/2 native CGUs and no LLVM/cache; all fourteen provider contracts passed.
Fresh same pinned Tokio subset: 149/149, native CGUs841→843/891,
LLVM compilation50→48, native-only processes63→64/84, LLVM loads21→20,
total refusals791→775, integer128 refusals21→7, ctpop128 refusals2→0.
Actual bitflags exact CGU now native. No helper/inspection/version/cache;
zero incomplete/orphans. Cross-platform CI pending.

Packed Darwin narrow stack remains a separate dependency gate: all seven
refusals are three syn CGUs. The pinned ZJIT IR conflates integer virtual
register width and ABI argument placement (`abi.place`, `callPlaces`,
`paramPlaces`); GP stack loads/stores are 8-byte instructions. Correct future
support requires optional per-argument ABI width and extension metadata on
calls and definitions, including indirect target and x8 sret exclusion,
width-appropriate loads/stores, frame size/alignment, and caller/callee
interoperation tests. Do not remove `stackFits` merely to improve coverage.

### Exact register-only Rust wide scalar pair arguments

Exact signal-hook-registry frontend dump shows `SigId` Rust `.pair`, `u128`
then `i32`, size32 align16, b_offset16, neither extension attribute.
Independent pinned stock assembly confirms Apple AArch64 and Linux x86-64
consecutive three GP argument registers even after odd scalar prefix, and
indirect return rather than an unsupported three-register return. Added
exact shape/target Rust-only direct call/definition lowering, all-three GP
fit gate, correctly counting sret only on x86-64, no broad stack/return/other
shape relaxation. Existing ZJIT suffices. Strict native Mac runtime, stock/native
object linkage both directions, negative spill/other shape refusal and mixed
parity, and all 15 local provider contracts passed. Hosted Linux native
execution remains pending (stock Linux assembly only proved locally); persistent
bidirectional test is included in both supported target CI suites.
Fresh pinned Tokio 149/149, native CGUs843→846/891, LLVM compile48→45,
fully native64→65/84, loads20→19, total refusals775→772, integer128 refusals7→4,
all other LLVM services zero. All three exact former sole units now native;
no sole wide integer refusal remains. Remaining 45 units: non-scalar direct
521 occurrences (33 units, 20 sole), SIMD205 (12,1), real variadic35 (8,8),
packed narrow-stack7 (3,3), other wide integer4 (2,0).

### Direct Apple AArch64 GP-only promoted variadic stack arguments

35 remaining real variadic refusals in eight sole CGUs use fcntl/ioctl/open/
openat with promoted integers or pointers. Independent pinned stock Rust
assembly and Clang C va_list oracle confirmed four unnamed signed/unsigned32,
64 and pointer slots at SP+0/8/16/24, odd three-register prefix and 16-byte
alignment; an explicit assembly adapter clearing only unused GP registers
matched the stock checksum. Eight named/register arguments + one stack also
passed. ZRMIR actual C variadic scalar fixed_count and direct ext=none.
Pinned ZJIT already uses eight-byte incoming/outgoing GP stack slots, so the
narrow direct C variadic adapter may insert zeros only after the exact fixed
register prefix, then place promoted GP extras (<=8). Does not relax normal
packed named stack guard or indirect/definitions/FP/aggregate/narrow
unpromoted/oversize calls. No dependency bump. Actual rebuilt strict libc and
independent C va_list native fixture stock parity passed, machine code confirms
exact slot placement and zero padding. Eight controls refuse strict but mixed
matches stock. All15 provider contracts and corrected exhaustive refusal
report passed. Same pinned Tokio 149/149, native CGUs846→854/891, LLVM45→37,
loads19→16, fully-native65→68/84, refusals772→737 and C-variadic35→0.
Remaining 37 units: nonscalar direct 521 occurrences(20 sole), SIMD205(1 sole),
packed named stack7(3 sole), wide integer4(no sole). All other LLVM counters
zero, no incomplete/orphans. Other targets unchanged. Cross-platform CI pending.

### Local memory-only SIMD byte splat

Exact sole SIMD intrinsic CGU mockall_derive07 contains two u8x16 splats in
core::str::pattern::simd_contains. Frontend confirms repr.vector size16
align16 sixteen unsigned 8-bit lanes; direct local memory-only lowering
validates shape and lane type and writes repeated-byte words at offsets0/8.
Stock/strict positive all256 values×16 lanes and adjacent sentinels passed;
actual machine code confirms mask/multiply/two stores. Other u16x8 strict
refusal and mixed parity preserved. All18 provider contracts passed. Same
fresh pinned Tokio 149/149; native854→855/891, LLVM37→36, loads16 unchanged,
68/84 fully-native unchanged, total737→721, SIMD205→189, exact
mockall_derive07 now native. No sole SIMD instruction refusal remains;
remaining 36 CGUs require vector ABI and/or packed stack, or mixed fixes.

Pinned ZJIT validator explicitly rejects vector params/returns/call args and
its shared ABI places only scalar f32/f64 in FP registers; current vector IR
contains v4i32,v2i64,v4f32,v2f64 only. Correct future dependency support needs
64/128-bit vector types for 8/16/32/64-bit lanes, ABI SIMD register and precise
stack width/alignment classification, call/return/parameter register moves
and spills, preserved lane semantics, independent stock mixed interop checks.
Do not remove ZRust's nonscalar ABI refusal or reinterpret vectors as GP
registers. Packed Darwin narrow named stack similarly requires independent ABI
width metadata and width-correct incoming/outgoing loads, as above.

### Packed Apple ARM64 named scalar stack after ZJIT #107

Merged ZJIT exact `500b922` now handles additive narrow width/signed metadata
with independently verified C and existing API compatibility. ZRust pinned
that commit; metadata only on named direct scalar GP stack spills with exact
size/alignment, ignores x8 sret for GP count, excludes indirect target,
leaves original named register and promoted unnamed variadic slots unchanged.
Unproven cast/pair mixed spills remain refused. Stock/C↔Rust direct/indirect
and sret, all signed/unsigned narrow widths, bool, trailing u64 passed strict
2/2 native, explicit LLVM parity; negative cast strict refusal/mixed parity.
Previous variadic fixture and eight refusal controls also pass. Same pinned
Tokio runtime149/149 native855→858/891, LLVM36→33, loads16→14, fully native
68→70/84, refusals721→714, packed7→0. Three previous sole syn CGUs now native.
Remaining33 CGUs: 20 sole direct vector ABI and13 mixed, non-scalar521,
simd189, int1284. All other service counters zero, no incomplete/orphans.
Separate ZJIT vector draft #108 handles only existing 128-bit vector types;
no ZRust vector ABI pin or enablement is implied. Full compiler parity and
LLVM removal remain pending.

### Existing 128-bit Apple ARM64 vector call transport after ZJIT #108

ZJIT #108 merged `448cd09` with additive `vector_abi` flag, existing four
128-bit types, real independent C ABI object checks and unchanged old enum
tags/API. ZRust pin and direct exact full-bit `repr.vector` 16-byte layout
selection enable 4×32/2×64 integer/float, C/Rust single result, typed Q memory
loads/stores and calls; reject unsupported widths/lanes and pair/sret-vector.
Stock/C oracles cover all four types, high bits, indirect and 9th stack
vector aligned after f32; strict2/2 native, explicit LLVM parity; negative
u8x16/vector-sret strict refusal/mixed parity preserved. Packed/variadic
previous contracts still pass. Same pinned Tokio149/149 native858/891 unchanged,
LLVM33, loads14, fully native70/84, total refusals714→598, direct non-scalar
521→390, SIMD189→204 newly visible, sole direct CGUs20→17. All other services
zero, no incomplete/orphans. Remaining measured shapes are 64-bit u8x8/i8x8/
u64x1, 128-bit u8x16/i8x16/u16x8/NEON Group and masks. More types/operations
require separate additive dependency design; current enum tags must remain
compatible with existing exhaustive Zig callers. No whole-backend claim.

### Apple ARM64 opaque D/Q vector transport after ZJIT #109

Merged ZJIT exact `063af6f` supports explicit optional shapes separate
from old public enum/union cases; ZRust exact pin and four full-bit natural
width/align forms 8×8, 1×64, 16×8, 8×16, same primitive/lane layout only.
Real C↔Rust NEON direct/indirect and mixed stack, signed byte + high bits,
stock/strict/auto/LLVM parity. Strict2/2 native; unsupported u16x4 and
vector+sret controls preserve strict refusal/mixed parity. Same pinned
Tokio149/149, native858→864/891, LLVM33→27, loads14 unchanged, native70/84
processes, total598→469, direct non-scalar390→0, SIMD204→415 more visible.
Remaining 21 sole / 6 mixed units, 16 SIMD-only and 4 opaque+indirect/pair
result-only, 1 i128-only. All other service counters zero, no incomplete/
orphans. No SIMD arithmetic or complete backend claim. Next evaluate
measured splat/eq/or/reduction with independent exact lane semantics.

### Apple ARM64 exact integer splat/bitwise after ZJIT #110

Merged ZJIT exact `3e7bdc3`, same-shape D/Q integer splat, AND/OR/XOR
without changing legacy API. ZRust exact full-bit natural-layout integer
intrinsics, prior cross-target unsigned u8x16 path retained; unsupported
shapes, floats and other intrinsics refused. Independent stock portable-SIMD
8 configurations, high bits/intermediates/sentinel, strict+auto2/2 native,
LLVM parity; eq/u16x4 negatives preserve fallback. Prior C vector ABI and
byte splat pass. Same pinned Tokio149/149, 864/891 native unchanged, LLVM27,
loads14, all other services zero, no incomplete/orphans. Refusals469→332
(SIMD415→278), splat120→28, or50→14, and8→0, xor1→0; no wholly native CGU
gained. Next exact eq/reduce_all/bitmask or opaque indirect/pair return
requires separate correctness proof; not full backend parity.

### Apple ARM64 exact opaque integer equality selection after ZJIT #111

Merged ZJIT exact `31248b2` supports opt-in identical opaque shapes
(8×8,1×64,16×8,8×16) with true all-one/false zero lane masks, no old API
changes, independent ABI/C oracle and full hosted CI. ZRust source
`47cd1f8888070af9b2e5ff3f50382bba869999b8` pins this merge and selects
only exact full-bit integer layout, both operands same primitive and
same shape, signed result lane of equal width/count, read both before
writing destination. Other predicates, floats, legacy Q4×32/Q2×64
comparison and unsupported shapes remain refused. Actual stock Rust
test fixture passes all eight signed/unsigned configurations (each
high-bit lane difference, all equal/different and sentinel), plus
negative cfg stock reference cases for eq Q4×32 and ne. The existing
host-gated `test-darwin-vector-ops` step requires actual strict/auto
2/2 native, zero LLVM, explicit LLVM parity and strict/refusal controls.
**Local ZRust rebuild/runtime and same Tokio not yet measured**: Mac
is at 26 GiB available near the 25 GiB guard. Hosted CI required;
no new coverage/timing claim. Last measured baseline remains 864/891.

Equality integration exact c7d6ed6 then passed hosted CI
https://github.com/pyrlyn/zrust/actions/runs/47316789006 all three
platforms, including actual macOS zig build test (the host-gated equality
oracle), smoke and provider fixture checks. Linux reviewed original
upstream stock46/46, auto46/46 (38 native,5 frontend,3 mixed), strict43/46
(38 native,5 frontend), 0 unreviewed executed. Same Tokio remains
unmeasured after equality; do not extrapolate.

### Apple ARM64 exact signed opaque SIMD reduction after ZJIT #112

ZJIT #112 exact ccc9226 passed hosted CI
https://github.com/pyrlyn/zjit/actions/runs/47317266657 all three, real
macOS 903/948 (45 skip), 102/102 steps including native Mach-O C-linked
executable and sign-bit oracle. Merged 6c3c5c0.
ZRust source 39e4dab792a3a626a609615be7f9c81e58768701 pins it and selects
simd_reduce_all only for exact full-bit signed opaque 8×8,1×64,16×8,8×16
lanes and boolean scalar result. Lowerer follows the lane sign bit, not
all-one equality, as the existing LLVM path does. Other shapes and
simd_reduce_any remain refused.
The Apple host-gated stock/strict/auto/LLVM parity fixture now includes
all four canonical mask shapes, one false lane per position, all
false/true; unproven Q4×32 reduction and reduce_any negative controls.
Noncanonical sign-bit semantics are tested in independent ZJIT C,
not with invalid Rust intrinsic inputs.
**Source-only ZRust checkpoint:** disk at the 25 GiB guard, no local
compiler/fixture/Tokio run. Actual hosted full regression required;
last measured workload remains 864/891 native before equality/reduction.


### N1 follow-up: opaque local transport in scalar-only result functions (source/hosted gate)

Pin ZJIT merge `a974fc334b3713c2df236b4073735ed8f494cdb8` (#113). Its exact three-host
CI run 47335076418 passed; macOS 102/102 steps, 906/951 tests with 45 skips, real linked
Mach-O C object and register/forced-spill JIT oracle for GP pair and x8 sret. This removes
only the blanket local-opaque-vector refusal for scalar-only i64+i64 or i64 indirect
result boundaries. The existing vector signature/call pair and indirect-result guards
remain intact; all other shape, target, CFG and operation checks remain intact.
The existing Darwin vector C ABI test gains 17 direct D8 and indirect Q8 call cases
inside external scalar-only result functions, exact payload and tail comparisons, stock,
strict, auto and LLVM positive output checks, and retained unsupported shape/vector-sret
controls. Consumer tests are pending hosted CI: no local Rust/Zig compile at 19 GiB free.
Do not report a new Tokio coverage figure; the earlier measured 48 blanket refusals in
8 CGUs (4 sole) are prioritization evidence, not predicted coverage gain.

### Native min/max RMW slice (Apple AArch64)

`max`, `min`, `umax` and `umin` were the last helpers of Apple AArch64 that LLVM wrote, and one of them sent the whole
helper object there. They are now native ([report](../../docs/perf/2026-12-t25-native-baseline.md)), so strict native
and `zjit-debug` build `tests/run-pass/atomics.rs` with no LLVM service.

### Native atomic helpers on every target of zjit

`atomics_x64.zig` encodes the helpers of x86-64, and the native writer and the symbol reader now know ELF, so the
helper object needs LLVM on no target of zjit ([report](../../docs/perf/2026-12-t25-native-baseline.md)). The contention
fixtures and `zjit-debug` of `atomics.rs` run on Linux x86-64 in CI too. Linux AArch64 has the words of Apple AArch64;
its objects were linked but not run, since there is no such CI host.
