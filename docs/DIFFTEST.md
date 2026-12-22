---
title: "Differential tests on generated programs"
tags:
  - zrust
  - guide
---

# Differential tests on generated programs

`scripts/difftest.py` generates Rust programs from a seed, builds each with stock rustc and with zrust's code
generators, runs them and compares what they print. It is the check of the code generators that does not depend on
someone having written the right test program: the programs mix integer widths, overflow modes, control flow, calls
and ABIs in ways nobody would write by hand, and every run of a seed is the same. The idea comes from Forge's
reference interpreter and random programs
([architecture](https://github.com/0xtlt/forge/blob/73734054e58bfc0325865247853fb67aa45cbd62/docs/architecture.md),
crate `forge-interp`); the oracle here is stock rustc, the pinned nightly that also loads the shim.

```sh
mise run build
mise run difftest -- --seed 1 --count 20                 # 20 programs, every configuration
mise run difftest -- --program 1:7 --keep /tmp/p17       # program 7 of seed 1, its builds kept
mise run difftest -- --program 1:7 --print               # just the source
mise run difftest -- --seed 1 --count 200 --minimize --save-fixtures tests/run-pass --json report.json
python3 scripts/test_difftest.py                         # the harness's own tests, no compiler needed
```

## What already checks the code generators

Before this harness, and still alongside it:

| What | Where | What it checks |
| --- | --- | --- |
| Run-pass programs | `tests/run-pass/`, `addRunPassTests` in `build.zig` | Hand-written programs, built by stock rustc and by zrust with and without `-O`, `// zjit: strict` ones with zjit alone; the output is compared with the header |
| zjit object checks | `addZjitObjectTest` | `llvm-readobj` and `llvm-objdump` read every object of a strict program in full |
| Refusal tests | `tests/zjit-refusals/`, `addZjitRefusalTests` | A refusal names its reason; `auto` falls back; every refusal is listed at `ZRUST_ZJIT_VERBOSE=2` |
| ZRMIR round trip | `addDumpTest`, `zrust-codegen --check` | The shim's encoder and the Zig decoder agree on every module of every run-pass program and of the shim crate |
| LLVM's verifier | `ZRUST_VERIFY_IR=1` (every test build) | The IR the lowering built, before the pass pipeline |
| zjit's verifier | always, in zjit's `compile` | Structure and types of every function zjit compiles (`ir.Func.verify`, the type check), and in safety-checked builds of zjit its register allocation |
| zjit's own optimizer tests | [pyrlyn/zjit](https://github.com/pyrlyn/zjit) `src/core/opt/testgen.zig`, `src/opt_tests.zig` | zjit's passes against its reference interpreter `ir.interpret` on random IR. zrust does not run zjit's optimizer (it compiles unoptimized code only), so these are zjit's tests, not repeated here |
| Upstream Rust tests | not on `main` yet; the draft of #52 adds a pinned, reviewed runner (`scripts/rust_upstream_suite.py`) | Reviewed files of `rust-lang/rust` `tests/ui` against stock rustc |

What was missing: programs nobody wrote, the same program through every code generator, and a way to tell a refusal
from a miscompilation from a compile failure on each of them.

## The programs

A program is generated from `(seed, index)` by splitmix64, so it is the same on every machine and Python version;
`scripts/test_difftest.py` holds a digest of the programs of seed 1, which only a deliberate change of the generator
may change. Each program has 4 to 12 functions. Each function is in a module of its own, so an unoptimized build gives
it a codegen unit of its own and a refusal moves only that unit to LLVM, and is called from `main` under
`catch_unwind`; `main` prints each result, or that it panicked, on a line of its own, and a panic hook prints the
panic's line, column and message. A mismatch therefore names the function.

What a program may contain, by features drawn per program (the report lists them):

- **Integers** of every width, 8 to 128 bits and `isize`/`usize` (128-bit ones in a third of the programs); literals
  at the edges (`MIN`, `MAX`, powers of two). **Overflow modes**: `wrapping_*`, `checked_*` (through `unwrap_or` and
  `match`), `saturating_*`, `overflowing_*`, and in half the programs the plain operators, which panic under
  `-C overflow-checks=on`, as do `/` and `%` by zero, `abs` of `MIN` and an index out of bounds. Shifts and rotations
  by any amount, bit counts, `swap_bytes` and `reverse_bits` (a third of the programs), `pow`, `min`/`max`, casts
  between every pair of scalar types.
- **Floats** (`f32`, `f64`) with `+ - * / %`, negation, `abs`, casts both ways, comparisons with NaN; `sqrt`, `floor`,
  `ceil`, `trunc`, `round` and `mul_add` in a quarter of the programs.
- **Control flow**: `if`/`else` as expressions and statements, `match` on integers with literal and range patterns,
  `for` and `while` loops with constant trip counts, `loop` with `break` values, nested up to three deep.
- **Calls** with 0 to 12 parameters (the stack beyond the registers), results that are scalars, pairs, structs and
  arrays, `#[inline(never)]` and `#[inline]` functions, `extern "C"` functions with `#[repr(C)]` structs.
- **Memory**: local arrays read and written at checked indices, slices passed as parameters (`get`, `len`, iterator
  folds), structs with array fields.
- **SIMD** in a fifth of the programs: `std::simd` vectors (`u32x4`, `i16x8`, `u8x16`, `i64x2`, `f32x4`) built,
  combined, rotated and reduced, passed and returned by value.
- **Aggregate joins** in a third of the programs (`aggregate_joins` in the report, with the number made in each):
  tuples, arrays and structs that come out of a control-flow join. That is an `if` or `match` whose arms build the value,
  a `for` loop that carries the value and replaces it only when a condition holds, or a `loop` that carries it and
  `break`s with it. They draw from a random stream of their own, so a program without them is the same text it was
  before they existed. Earlier reports still name the same programs; with them on, programs 2, 4 and 6 of seed 1
  changed. MIR has no phi nodes: such a join is one local assigned on several paths, and whether a code generator turns
  it into an SSA join depends on the layout.

What a program never contains: undefined behaviour (no `unsafe`), loops that might not end, calls to a function
defined later (no recursion), and results that differ by the specification rather than by a bug: float `min`/`max`
(of `-0.0` and `+0.0`), `copysign` and NaN signs, and the bits of a NaN, which are printed canonicalized. A panic in
an `extern "C"` function aborts, so those never panic. The cost of the calls of a function is bounded, so no program
runs long.

## The configurations

| Name | Compiler | What it shows |
| --- | --- | --- |
| `stock-O0` | stock rustc | The oracle |
| `stock-O2` | stock rustc `-C opt-level=2` | A program both stock builds do not agree on is not a valid test: it is counted as `invalid` and not run further |
| `zjit-O0` | zrust, `ZRUST_BACKEND=zjit` | zjit alone, no LLVM: actual native code |
| `zjit-O0-g` | the same with `-g` | With line tables |
| `zjit-O0-mir2` | the same with `-Zmir-opt-level=2` | zjit on MIR that rustc's MIR passes of `-O` have rewritten |
| `auto-O0` | zrust's default | zjit for each unit it accepts, LLVM for the rest; the report counts the units of each and keeps every fallback reason |
| `llvm-O0` | zrust, `ZRUST_BACKEND=llvm` | LLVM's `default<O0>` |
| `llvm-O2` | zrust `-C opt-level=2` | LLVM's `default<O2>` |

Every compilation gets `--edition 2021 -C overflow-checks=on -C debug-assertions=on`, so optimized and unoptimized
builds have the same semantics. zrust compiles with `ZRUST_VERIFY_IR=each` (`--verify 1` for the check before the pipeline alone): LLVM verifies a module before its pipeline
and after every pass of it, so a pass that breaks the IR is named. zjit verifies every function it compiles anyway.

**Before and after.** zrust runs no optimizer of its own: an unoptimized build goes to zjit, which compiles the IR the
lowering built as it is, and an optimized one goes to LLVM's pipeline. So the stages a program is compared across are
rustc's MIR passes (`zjit-O0` against `zjit-O0-mir2`, `stock-O0` against `stock-O2`), the two code generators on the
same MIR (`zjit-O0` against `llvm-O0`) and LLVM's pipeline (`llvm-O0` against `llvm-O2`), each against the oracle.
LLVM's individual passes are verified (`each`) but not run one at a time, and their times are not reported: the
C API has no per-pass timing. The report has, for each configuration, the compile's wall and CPU time and peak RSS
(from `wait4`, of the compiler process and the children it waited for) and the program's run time.

## Results and what they mean

| Result | Meaning |
| --- | --- |
| `match` | Same output and exit status as `stock-O0` |
| `mismatch` | It compiled and ran and printed something else: a compiler bug |
| `refused` | zrust or zjit said a construct is not supported, with the reason: a known gap, not a bug |
| `error` | The compiler failed in another way (a crash, LLVM's verifier, inconsistent ZRMIR): a bug. In `auto-O0` also a unit zjit failed on without a refusal, which LLVM then compiled: the build works, but zjit has a bug the fallback hides |
| `timeout` | The compile or the run took too long |

The program's status is `ok`, `invalid` (the stock builds disagree) or `generator-error` (stock rustc rejects the
program: a bug of the generator). The exit code is 1 when anything is a `mismatch`, an `error`, a `timeout` or a
`generator-error`; refusals do not fail the run, they are counted. `--json` writes every record: the environment
(zrust commit, zjit pin, `rustc -vV`, host, CPU), each program's features, each configuration's result, detail,
times, RSS and fallback reasons.

**Minimizing.** `--minimize` reduces each failure: it keeps the function the first differing line names and the ones
it calls, then removes lines while the program fails **the same way** and stays valid (stock rustc compiles it and both
stock builds agree). The same way means the same result and, for a mismatch, the same function; for an error, the same
message once the unit, names in backticks and numbers are left out. A mismatch is therefore never reduced into a
compile error, a refusal or a mismatch of another function, nor one error into another; a refusal, a match or a timeout
is no failure to keep. `--save-fixtures <dir>` writes the result with a run-pass header made from stock rustc's
output, and only when one more check of the reduced program still fails the same way (`minimized_reproduces` in the
report). The reduced program is a starting point: the fixture committed for a bug is written by hand from it, with a
comment that names the seed and the configuration. `scripts/test_difftest.py` checks all of this against a stand-in
compiler whose every outcome is known.

## Bugs found

| Program | Configuration | Bug | Regression test |
| --- | --- | --- | --- |
| `1:2`, before the generator drew `bit_intrinsics` per program | `llvm-O2`, and `zjit-O0-mir2` on the reduced program | rustc's MIR optimizer turns `a[i]` with a constant `i` into a constant-index projection even when `i` is out of bounds, behind the bounds check that always panics. Both code generators rejected the projection as inconsistent ZRMIR, so zrust did not compile a program stock rustc compiles | `tests/run-pass/const_index_out_of_bounds.rs` |
| `2:143` | `zjit-O0` (all three zjit configurations); hidden by the fallback in `auto-O0` | zjit's inline `saturating_add`/`saturating_sub` read a 128-bit operand as a scalar and blamed the ZRMIR instead of refusing it | `tests/zjit-refusals/wide_saturating.rs` (since T43.4 `tests/run-pass/wide_ops.rs`) |

Each fix is a pull request of its own. The runs, what keeps units on LLVM and what the harness costs are in
[`perf/2026-12-t26-difftest.md`](perf/2026-12-t26-difftest.md). The first run with aggregate joins is in
[`perf/2026-12-difftest-aggregate-joins.md`](perf/2026-12-difftest-aggregate-joins.md).

## In CI

`mise run smoke` runs the harness's unit tests and the programs of seed 1 with indices 0 to 11 in every
configuration. On an Apple M3 Max that takes about 9 s; the generated programs are small, so the time goes to the
eight compilations of each.
