---
status: in progress
priority: P1
complexity: 3
readiness: 80%
agent: Claude Code / claude-fable-5-2
---

# T56. Five hundred of rustc's own run-pass tests, at 90%

The last part of phase A7 (`docs/AGENT_PROMPT.md` §9): a list of about 500 `run-pass` tests from rustc's `tests/ui`, a
runner that prints how many pass, and CI that fails when one that passed stops passing. The phase is done at 90%.

`scripts/rust_upstream_suite.py` (T25) already runs 46 such files, each read by hand. It compares with stock rustc and
accounts for the code generator, and that part is reused. What is missing is the number of tests, a choice of them that
says something about the rest, and a gate.

Done means:

- `tests/ui-subset.txt` lists 500 tests by path and SHA-256, chosen by a rule and not by whether they pass.
- `mise run ui-subset` prints the pass rate, compared with stock rustc at the same commit.
- At least 90% pass with the default code generator. Every failure is either fixed or listed with its reason.
- Hosted CI runs it on Linux and fails on a failure that is not listed. Strict zjit is reported beside it: a refusal is
  a gap in coverage and does not fail CI, a wrong result does.

## Execution plan

1. `scripts/rust_ui_subset.py select`: the `run-pass` tests of the pinned commit whose directives the runner supports
   and whose source does not reach outside the process (files, network, processes, environment, C code, assembly, other
   source files), in path order, and of those 500 at even distances. Nothing about the choice looks at a result.
2. `scripts/rust_ui_subset.py run`: the cases through `run_case` and `compare` of the existing runner, some at a time,
   with a gate. `rust_upstream_suite.py` learns the `edition` directive and three that change nothing.
3. Unit tests without a fetch or a compiler, beside the existing ones.
4. The first full run on a hosted runner, because the runner's own guard refuses a machine as loaded as this one. Each
   failure is reduced and fixed, or listed with its cause and, where it needs a change in zjit, named as such.
5. `docs/UPSTREAM_TESTS.md`, `roadmap.md`, `.github/workflows/ci.yml`.

Out of scope: tests with several revisions, auxiliary crates or flags of their own; optimized builds; the rest of the
2,605 tests the rule allows.

## What the first run found

Hosted Linux, `134ff2c`: 488 of 500 pass by default (97.6%) and 477 with strict zjit. Of the twelve:

| Tests | Cause | What became of it |
| --- | --- | --- |
| `tracked-trait-obj.rs` | the caller location of a method call was the start of the expression, not the method's name | fixed in the shim; `tests/run-pass/caller_location.rs` |
| `derive_coerce_shared.rs` | the rvalue `reborrow` was lowered nowhere | fixed in both code generators; `tests/run-pass/reborrow.rs` |
| `intrinsic-volatile.rs` | `volatile_set_memory` and the two volatile copies were lowered nowhere | fixed with LLVM; `tests/run-pass/volatile_memory.rs`. zjit still refuses them on purpose (T43.2) |
| `type-name.rs`, `generator_capture_no_lend.rs` | `rustc_public` panics on the type of an async or `iter!` closure | a limit of the pinned rustc, listed |
| `unsized-parameters.rs` | arguments without a known size, an unstable feature | listed |
| `binops.rs`, `cast-region-to-uint.rs` | they print addresses | the runner no longer compares output that stock does not repeat |
| `spawn-fn.rs`, `task-comm-3.rs` | their threads print in any order | the same, for every source with threads |
| two modules of other tests | they say `run-pass` and have no `main` | the rule leaves such files out |

With strict zjit on x86-64 another eight stop at `llvm.x86.sse2.pause`, which the standard library's channels use.
