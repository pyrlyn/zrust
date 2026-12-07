---
status: in progress
priority: P1
complexity: 3
readiness: 50%
agent: Anthropic / claude-opus-5-5
---

# T31. zjit: intrinsics with a body of their own, built in place

After T29 and T30, zrust's unoptimized builds of Forge's benchmark programs still run slower than stock rustc's and
Forge's. Part of the gap is calls LLVM never makes: an intrinsic that has a body (`rotate_left`, `integer_min`,
`select_unpredictable`, `cold_path`, ...) is a call to that body under zjit, and the body often calls another
function for one shift or comparison. LLVM lowers them to an instruction or two at every optimization level. Across
the twelve programs, zrust's executables call such bodies from 140 places, 62 of them `cold_path`.

Done when zjit builds the hot ones itself, with the same results (the run-pass programs, a strict fixture over every
edge of the widths, the differential run), no unit newly refused, an intrinsic of a type zjit does not take still
calling its body, and the run time, compile time, peak RSS and size of the twelve programs before and after written
down.

## Execution plan

1. `src/codegen/zjit/body.zig`: `lowerWithoutFallback`, called from `lowerCall` for an intrinsic with a body, builds
   `cold_path`, `is_val_statically_known`, `integer_min`/`integer_max`, `disjoint_bitor`, `rotate_left`/
   `rotate_right`, `unchecked_funnel_shl`/`unchecked_funnel_shr`, `select_unpredictable`,
   `typed_swap_nonoverlapping` (up to `inline_copy_max` bytes) and `sqrt` (`f32`, `f64`); for any other type it
   returns false before emitting anything, and the body is called as before.
2. `tests/run-pass/native_intrinsics.rs` (`zjit: strict`); `docs/ZJIT.md`.
3. Check: `mise run test`; `scripts/difftest.py` (pull request #58) seeds 2 and 3; `docs/perf/data/t29/measure.py`
   against T30, raw data under `docs/perf/data/t31/`.
