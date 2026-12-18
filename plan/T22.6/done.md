# T22.6. `zrust-codegen` without libLLVM at startup

Merged in [#41](https://github.com/pyrlyn/zrust/pull/41) (`b6a80b9`).

What uses LLVM is a library of its own, `libzrust_codegen_llvm`, which `zrust-codegen` loads on first need and refuses
if it is missing or of another build (`src/codegen/llvm_library.zig`, `docs/ZRMIR.md` §8.2). A launch without LLVM went
from 18.7 to 2.7 ms of CPU, and 83 of the 274 launches of a clean tokio test build are such.

Checked then: all 1,204 object files are byte-identical to main's, and `zig build test` passed on macOS and on Linux
AArch64. Checked when closing: `zrust-codegen --help` loads neither half of LLVM, `--version` loads both. The pull
request's hosted build failed on a broken link in `docs/benchmarks/ZBMK.md`, not its own; with main at `688bacc`, which
has the change and the fixed link, it passed on Linux, macOS and Windows.

Left in `ideas.md`: the helpers object and a warm object cache without LLVM.
