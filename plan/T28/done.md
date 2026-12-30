# T28. Optimization across codegen units and crates: done

The audit is in [`docs/CROSS_CGU.md`](../../docs/CROSS_CGU.md), the numbers in
[`docs/perf/2026-12-t28-cross-cgu.md`](../../docs/perf/2026-12-t28-cross-cgu.md).

| Condition | Evidence |
| --- | --- |
| An opt-in for a measured gain | `-C codegen-units=1`, which rustc and Cargo already have, needs no code of ours: a hot call that sixteen units leave takes 0.95 s, one unit 0.09 s, as fast as stock rustc. Merging LLVM modules ourselves would give LLVM the same module and lose reuse, so it is not built |
| What is not supported is refused | `-C lto=thin` and `fat` failed at the link with undefined symbols; the shim now refuses them before compiling and names `-C lto=off` |
| Inlining, generics, globals, exports, panics, mixed native and LLVM linking | `tests/multi-crate` in six configurations against stock rustc, in `zig build test` |
| Incremental edit and revert | `zig build test-edit-kinds`: six kinds of edits in a library and its program, each made and taken back, strict and with `--release` |
| Debug information | `zig build test-line-coverage`: 14 of stock's 14 lines without optimization in both code generators; 11 of 12 with it, and the twelfth has no instruction of its own |
| Cold, warm and edit builds, run time, size, peak memory | The two programs of `docs/perf/data/t28` and Tokio with sixteen units and one |

The edits found a defect: an optimized incremental build reused no unit, because rustc offers those only as they were
before LTO. They are reused now. In Tokio a rebuild after an edit takes 5.2 s of CPU time instead of 18.0 s.

Known gaps:

- `-C linker-plugin-lto` for a library gives no diagnostic; it produces machine code, not bitcode.
- An optimized crate of several units can be slower than stock rustc's, which runs local ThinLTO by default. Doing
  something about that by default is an idea in [`ideas.md`](../../ideas.md) for the owner to decide.
- Tokio was measured on a busy machine; the table has CPU times for that reason.
