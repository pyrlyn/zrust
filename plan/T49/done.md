# T49. Build and test regex and ripgrep in strict mode

`zrust cargo test --workspace` passes the tests of regex 1.13.2 (1,413) and ripgrep 16.0.0 (1,377), as stock rustc does,
with every counter of the LLVM backend at zero. serde (479) passed before.

[pyrlyn/zjit#129](https://github.com/pyrlyn/zjit/pull/129) lets a vector argument stand beside a result in memory or in
a pair, which its code generator already placed. Here: the new pin, the checks in `src/codegen/zjit/body.zig` that
mirrored the old refusal, and an interop test against stock rustc in both directions (`zig build test-vector-abi`).

Strict mode refuses 26 of 1,000 generated programs, 158 before; none gives a wrong result. The
[report](../../docs/perf/2026-12-t49-strict-crates.md) lists the reasons. `mise run ci` passed on Apple Silicon.
