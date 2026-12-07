---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Anthropic / claude-opus-5-5
---

# T26. Differential tests of the code generators on generated programs

GitHub issue pyrlyn/zrust#54. The code generators are checked by hand-written programs only. Generated programs, built
by stock rustc and by every code generator of zrust and compared, find what nobody thought to write, and tell a refusal
(a known gap) from a miscompilation or a compile failure (a bug), and actual native code (zjit alone) from the LLVM
fallback.

Done means: a seeded generator of well-typed programs without undefined behaviour that covers integer widths, overflow
modes, control flow, calls, memory bounds, SIMD and ABI cases; a runner that builds each program in stock and zrust
configurations (zjit strict, zjit on MIR-optimized code, auto, LLVM unoptimized and optimized) with per-pass IR
verification, classifies each result, records times, peak RSS and native/fallback units, and minimizes failures; fixed
seeds that reproduce; a bounded run in CI; a fixture for each compiler bug it finds; documentation of what already
checks the code generators and what this adds. No production optimization change.

## Execution plan

1. Inventory the existing verifiers, interpreter, fixtures, passes and upstream test mappings (`docs/DIFFTEST.md`).
2. `scripts/difftest.py`: splitmix64 generator, configurations, classification, JSON report, minimizer;
   `scripts/test_difftest.py`: generator determinism (golden digest of seed 1), parsing, summary.
3. `ZRUST_VERIFY_IR=each`: LLVM verifies after every pass (`LLVMPassBuilderOptionsSetVerifyEach`).
4. `mise run difftest`, and seed 1 (12 programs) in `mise run smoke`, which CI runs on Linux and macOS.
5. Run larger seeds on Apple Silicon; fix each bug found in its own pull request with a run-pass fixture.
6. Verify: `mise run ci`, the harness tests, the reviewed upstream suite of #52 on a local integration build.
