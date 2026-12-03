---
status: in progress
priority: P3
complexity: 4
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.6. `zrust-codegen` without libLLVM at startup

Every launch of `zrust-codegen` loads libLLVM, whether or not anything of the crate goes to LLVM: 18.5 ms of CPU against 2.3 ms for a Zig program without it (`zrust --version`). A clean tokio test build launches it 274 times.

Done means: the half of the code generator that uses LLVM is a dynamic library of its own, installed next to the shim, and `zrust-codegen` loads it the first time something needs LLVM: a unit that goes to LLVM (an optimized build, `ZRUST_BACKEND=llvm`, `--emit=llvm-ir`, a unit zjit refuses), the object of the atomic helpers, the helpers of an earlier object, `--version`, and the object cache, whose keys depend on the LLVM that is loaded. A launch that needs none of these never loads it. Every guard stays: a library that is missing, or is not the one this `zrust-codegen` was built with, is an error that names it; an LLVM built without threads still compiles one module at a time; the object cache and the incremental cache still depend on the code that lowers to LLVM.

What it cannot reach: in a clean tokio test build LLVM compiles a unit in 61 of the 274 launches and writes the helpers object in 170, so 191 launches still load it. The other 83 stop paying for it.

Check: `zig build test` passes, with tests for a launch that needs no LLVM (it runs where the library is not installed), for the error a missing library gives, and for the identity the two halves compare; the object files of a clean tokio test build are byte-identical to main's; the cost of a launch, the code generator on replayed streams and the whole build are measured against main as the baseline is.

## Execution plan

1. `src/codegen/llvm_abi.zig`: the C interface between the two halves, and the identity they compare.
2. `src/codegen_llvm.zig`, the root of the library: compile a unit from its bytes, write the helpers object, read the helpers an object names, report LLVM's version. `src/codegen/atomics_llvm.zig` takes the LLVM half of `atomics.zig`.
3. `src/codegen/llvm_library.zig` in `zrust-codegen`: find the library next to the shim, load it once, compare identities, register LLVM's backends; the calls into it. `src/codegen.zig` keeps what both halves share; the choice between zjit and LLVM moves to `src/codegen/compile.zig`.
4. `src/codegen_main.zig`: a unit that goes straight to LLVM is handed over as bytes, not decoded twice; no LLVM at startup unless the object cache is on.
5. `build.zig`: the library, linked to LLVM; `zrust-codegen` without it; unit tests of both.
6. The shim's `backend_identity` covers the library too.
7. Tests, then measurements: launch cost, replayed streams, `rt_common` under rustc, the whole build, main against this, alternating, median of 3; objects compared with main's.
8. Docs: `README.md`, `docs/ZRMIR.md` §8, `docs/BENCH_TOKIO.md`, `toolchain.md`.

Found on the way and fixed with it: an optimized build never used the object cache under `ZRUST_ZJIT_VERBOSE`, because the level of a module was only looked for in the JSON form and a build sends the binary one.

Out of scope, recorded in `ideas.md`: a build that takes its objects from the object cache without loading LLVM, and helpers that do not need LLVM.
