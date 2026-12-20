---
title: Checked MIR execution on Apple Silicon
tags:
  - zrust
  - guide
---

# Checked MIR execution on Apple Silicon

This prototype runs one small Rust source file and returns its process status. Install the [pinned tools](../toolchain.md), build the separate host tool, then try the same workload in both modes.

```sh
mise install
mise run build-mir
zig-out/bin/zrust-run-mir --no-jit --trace tests/mir/compute.rs
echo "$?"  # 74
zig-out/bin/zrust-run-mir --threshold=32 --trace tests/mir/compute.rs
echo "$?"  # 74
```

The fixtures deliberately return nonzero values. Run these examples in a shell without `set -e`. The equivalent `mise run run-mir -- tests/mir/short.rs` reports the expected status 42 as a failed task. Omit `--trace` for quiet execution. Omit the entire experiment by using the regular driver. The default build and release packages do not install this binary.

## Contract

- The CLI accepts one file on `aarch64-apple-darwin`. It fixes edition 2024, one binary crate, one codegen unit, opt level 0, debug assertions on, no debug info, panic abort and overflow checks **off**. Addition, subtraction, multiplication and negation wrap in two's complement. Ordinary checked dev builds can panic on these overflows. The stock oracle uses the same flags as the experiment.
- The entry is a local `fn main()` returning unit. Normal return yields zero. The only observable boundary is the low byte of the first `std::process::exit(i32)`, including from a nested call. There is no application stdout, argv or environment access. A tool failure can share an exit code with a program. Check diagnostics and the final trace event in automation.
- Local direct functions may have zero to two arguments. The scalar subset covers `i32` and `bool`, unit and never locals, immediate values, plain local copies and moves, assignment, the arithmetic above, bitwise AND/OR/XOR, comparisons, `goto`, integer switches, loops, calls and returns. A frame holds at most 256 locals. Nesting is limited to 64 frames. The interpreter imposes no step limit.
- rustc checks the source, including types and borrows, with `-Funsafe-code`. The supported set is defined on emitted MIR. Syntax optimized away before export cannot be diagnosed by the VM. A projection, non-scalar local, assertion, division, drop, cleanup block, indirect or unrecognized external call, static or global assembly is refused. There is no general FFI, unwinding, async executor, thread support, dependency loader or std runtime. Treat inputs as trusted compiler inputs. This is not a sandbox.

## Frontend and interpreter

[The host tool](../src/mir_main.zig) starts the pinned rustc with the installed shim and waits for a successful exit. [The shim](../shim/src/backend.rs) takes a private branch only when both `ZRUST_ZRMIR_ONLY` and `ZRUST_RUN_MIR` are set. This enters rustc's backend callback after analysis. The callback exports data and returns an empty module list. The existing dump guard skips linking. The runner points both the object generator and linker at `/dev/null`.

[The encoder](../shim/src/encode.rs) uses `collect_and_partition_mono_items`, local `MonoItem::Fn` instances and the same `Instance::body()`, ABI and layout queries as normal builds. A generic call refers to a concrete instance. rustc's `process_exit` diagnostic item identifies the exit boundary even with shadowing or renaming. The pinned sysroot supplies compiler metadata. Generic std startup bodies and the allocator shim are omitted. No std object or dependency code executes in the VM. A private stdout envelope carries export duration, the optional exit symbol index and one binary [ZRMIR](ZRMIR.md) unit. Only a freshly spawned compiler supplies that stream. The CLI accepts no saved MIR or machine-code file.

Directly walking decoded ZRMIR would avoid a second representation. It would still require a full supported-operation check before the first side effect, and would revisit hex constants, places and symbol references in the loop. [Preparation](../src/mir/program.zig) instead resolves them once during that check. It keeps the original MIR for promotion. This adds a measured preparation cost and avoids lowering every cold function to register IR. The pinned [ZJIT reference interpreter](https://github.com/pyrlyn/zjit/blob/bb4c7bb90755d8167e7281e4f34a9f789683aaf2/src/core/ir.zig) dispatches calls to real pointers, which would require another call mechanism here. No rustc-specific representation becomes a public API.

## Promotion

[The VM](../src/mir/vm.zig) counts entries per concrete function. On return from the threshold call (default 32, positive integer), the first qualifying non-entry frame gets the session's only attempt. The active frame finishes interpreted. There is no recursion transfer, background work or on-stack replacement. The interpreter continues on refusal, emits a reason on stderr and does not keep trying.

[The bridge](../src/mir/promote.zig) accepts a self-contained, non-unwinding, non-variadic `extern "C" fn(i32) -> i32` with direct signed 32-bit argument and return layouts. This is a local function with a known invocation ABI. Rust-ABI functions remain interpretable. Calls inside the leaf, special alignment, sections and target features are excluded. The bridge reuses [body.lower](../src/codegen/zjit/body.zig), verifies the register IR and runs the pinned AArch64 compiler. It writes no object. [JitRuntime.add](https://github.com/pyrlyn/zjit/blob/bb4c7bb90755d8167e7281e4f34a9f789683aaf2/src/core/jit_runtime.zig) rejects unresolved relocations and handles Darwin MAP_JIT, thread write protection and instruction cache invalidation. The returned mapping outlives every dispatch and is released at VM exit. No LLVM or ORC fallback exists in the runner.

Trace timestamps are monotonic nanoseconds from inside the runner. `frontend_done` includes rustc lifetime and reports the nested export duration. `prepared` follows validation and lowering. `first_step` records the first executed assignment or terminator dispatch. `jit_attempt` and `jit_done` bound the synchronous attempt. `steady` follows scratch disposal and marks the same threshold in interpreter-only runs. `native_return` records the first returned native value and input. `result` counts only completed native calls. `mir_memory` reports the host process peak separately.

## Verification

```sh
mise run test-mir
mise run check-mir-backend -- --summary all
mise run test-zrmir
mise run test-zjit-coverage
mise run test-backend-audit
mise run build
mise run bench-mir -- --out target/my-mir-run --rounds 8
```

`--out` names a new directory under an existing parent only you can write to (`target/` above); the benchmark refuses
`..`, an existing directory and a parent others can write to, as `bench-cargo` does.

[End-to-end tests](../scripts/test_mir.py) compare stock Rust, interpreted and tiered results. They check a nested exit, shadowing, generic instances, overflow in both directions, a cold function, a refused ABI, the last-call compilation case and a high threshold. An ad hoc hardened copy of the runner without a JIT entitlement exercises the actual ZJIT mapping refusal. It must finish the edge case with status 57 and no native calls. The compiler observer checks both disabled executable paths, backend audit silence and an empty output directory. See the [measurement report](perf/mir-run.md) for the preparation and execution boundaries.
