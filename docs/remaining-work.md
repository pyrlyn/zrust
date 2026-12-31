---
title: Remaining work
tags:
  - zrust
  - plan
---

# Remaining work

What is left to do, as of 2026-12-31. The plan cards in [`plan/`](../plan/README.md) stay the record of detail; this
note only says what is open, in what order, and when it is done.

ZRust builds programs and Tokio's tests on macOS arm64 and Linux x86-64. Unoptimized code goes through zjit, optimized
code through LLVM. The two goals of the [roadmap](../roadmap.md), cold debug builds ten times faster than stock Rust
and incremental rebuilds under 100 ms, are not reached yet. There is no release. Three plan cards are open: T24, T25
and T55.

## P1: next

- [ ] **Publish the first release.** People can install ZRust without building it. Done when the
  [Release workflow](release.md) has published a tag with archives for both platforms, an install from the archive
  works on a clean machine, and the Homebrew formula is in the tap. Source: [Release workflow](release.md).
- [ ] **Make cold debug starts independent of project size (T55).** Build time should depend on what changed. Done
  when the scenarios in the card's table meet their goals, for example 800 crates at most 0.3 s above 50. Source:
  [T55](../plan/T55/task.md), [results so far](perf/t55/results.md).

## P2: planned scope

- [ ] **Finish the unoptimized native backend (T25, N1).** No unit of a supported debug build should need LLVM. Done
  when strict builds pass the run-pass programs and the Tokio suite on both platforms, and every refusal has a clear
  message. Source: [T25](../plan/T25/task.md), [#55](https://github.com/pyrlyn/zrust/issues/55),
  [what zjit refuses](ZJIT.md).
- [ ] **Describe variables and types in debug information (T25, N4).** Debuggers see only lines today. Done when a
  debugger shows locals, their types and inlined frames at `-C debuginfo=2`. Source: [T25](../plan/T25/task.md),
  `src/codegen/debuginfo.zig`.
- [ ] **Add a native optimization pipeline (T25, N2).** Optimized builds always use LLVM today. Done when each
  supported optimization level passes the same differential tests without LLVM, with measured speed and size. Source:
  [T25](../plan/T25/task.md).
- [ ] **Bring the Tokio target directory to 200 MB (T24).** It takes 260 MB after a cold build and 550 MB after the
  first revert. Done when the live budget report passes in both states with debugging and incremental builds intact.
  Source: [T24](../plan/T24/task.md), [the budget report](SMALL_TARGET.md).

## P3: later

- [ ] **Own linking and offer a build without LLVM (T25, N3 and N5).** Done when CI builds and runs the native
  pipeline on a machine without LLVM. Source: [T25](../plan/T25/task.md).
- [ ] **Decide on real LTO.** Optimization across units and crates is measured and documented, and `fat` and `thin`
  LTO of a program are refused. Done when the owner has chosen between support and a lasting refusal. Source:
  [#53](https://github.com/pyrlyn/zrust/issues/53), [cross-unit optimization](CROSS_CGU.md).
- [ ] **Close smaller gaps.** Unwinding on MSVC and wasm, C-variadic definitions, `-C target-feature` and others. Done
  when each is supported or refused with a clear message. Source: "Known gaps" in
  [`plan/README.md`](../plan/README.md).
- [ ] **Repair the update check for LLVM.** Renovate cannot look up the `llvmdev` package. Done when the dashboard
  shows no lookup warning. Source: [#151](https://github.com/pyrlyn/zrust/issues/151).

## In progress

- [#117](https://github.com/pyrlyn/zrust/pull/117), draft: dependents stay as they are when only function bodies below
  them changed (T55, stage 2).
- [#148](https://github.com/pyrlyn/zrust/pull/148), draft on top of #117: an edit that only moves lines keeps the
  crate hash.
- [#159](https://github.com/pyrlyn/zrust/pull/159): backup of an experiment with a resident incremental compiler.
- [#160](https://github.com/pyrlyn/zrust/pull/160) to [#169](https://github.com/pyrlyn/zrust/pull/169): other backups
  of working copies, to be sorted out.

[#54](https://github.com/pyrlyn/zrust/issues/54) (differential testing) is still open although its harness is on
`main`; see [Differential tests on generated programs](DIFFTEST.md).
