---
title: Review notes (Dec 27)
tags:
  - zrust
  - research
---

# Review notes (Dec 27)

Scope: `main` at `09402c5`, mainly what changed since Dec 24 and is not in the drafts #117 and #148: the crate cache and workspace remapping (`src/crate_cache.zig`, `src/workspace_path.zig`, #171 and #175), the deferred MIR check (#177), the direct MIR recheck (#176) and the codegen timings (#173), plus the Python scripts and their tests. No Zig toolchain was available, so the Zig code was read, not built or tested. The Python tests were run: all pass except the two items below that depend on the host. No bug with a confirmed wrong result was found. Background: [Workspace path remapping and the crate cache](../WORKSPACE_CACHE.md).

## 1. The crate cache rewrites paths without a path boundary

`src/crate_cache.zig` (`rewrite`, used by `toPlaceholders` and `fromPlaceholders`) replaces every byte-level occurrence of the workspace root, while the key side (`replacePath` in `src/workspace_path.zig`) only replaces the root when it is followed by a separator, `=`, `:` or the end. With a target directory next to the workspace whose name starts with the root's name (root `/w/app`, `CARGO_TARGET_DIR=/w/app-target`), the stored dep-info gets `/zrust-workspace-target/...` instead of `/zrust-target/...`, because the root is replaced first. The key of that compilation is the same for a second checkout whose target directory is elsewhere, so restoring there writes a dep-info that names `<root>-target/...` instead of the real target directory. Cargo only reads the dependency lines, so the visible effect is small today, but the two sides should agree.

Suggestion: give `rewrite` the same boundary rule as `replacePath` (or share one function), and add a test with a sibling target directory such as `/w/app-target`.

## 2. Two Python tests depend on the host

- `scripts/test_bench_slots.py` (`test_trace_wrapper_keeps_status_and_input`) runs `bench_slots.CODEGEN_TRACE`, which calls `/usr/bin/time` and `perl`. On a host without `/usr/bin/time` the wrapper exits 127 and the test fails. Suggestion: skip the test when `/usr/bin/time` is missing, or let the wrapper fall back to the shell's own timing.
- `scripts/test_mir.py` needs `zig-out/bin/zrust-run-mir`, `xcrun`, `sandbox-exec` and a `std` for the target; without them 104 of its tests fail instead of being skipped. Suggestion: skip with a reason when the built tools or the macOS-only programs are absent, as `test_crate_cache.py` already does.
