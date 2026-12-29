# T31. zjit: intrinsics with a body of their own, built in place

Merged in [#63](https://github.com/pyrlyn/zrust/pull/63) (`2869891`). `lowerWithoutFallback` in `src/codegen/zjit/body.zig` builds the intrinsics the task
names; for any other type the body is called as before. Test: `tests/run-pass/native_intrinsics.rs` (`zjit: strict`).

The twelve programs call such a body 59 times and not 140, with no unit newly refused
([report](../../docs/perf/2026-12-t31-native-intrinsics.md)).
