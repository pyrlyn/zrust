# T23. Compiler correctness and workflow checks

Compared the driver, the shim, ZRMIR, LLVM and zjit code generation, caches, test harness, CI and documentation against the behavior of main at `3493e6f`. The standalone code generator tests use the existing atomic operations fixture. The graph tests use Zig's allocation failure injection and the existing sample graph.

| Commit | Regression and outcome |
| --- | --- |
| 6f45b9c | A hard-linked object retained its original bytes after helper generation. |
| 879cb51 | Strict zjit refused an atomic module without helpers even after a cache hit was possible in helper mode. |
| 815abe9 | Component construction freed every allocation when appending an owned slice failed. |
| 9c8e84d | Failed insertions left all three graph arrays at their original lengths. |
| 8656b65 | Checking a module with previous helpers produced no file. |
| e4f64da | A clean `mise run -j 3 ci` completed in order. The original smoke task failed because the driver was missing. |
| 96b4e3e | An attached `-oFILE` built a working program without rustc's conflicting output directory warning. |
| 063619b | Both hello examples used the actual output path and the program printed `hello`. |
| 216e409 | Local documentation links resolved, including the license and the incremental compilation section. |

## Verification on Apple Silicon

- `mise run build`, `mise run test -- --summary all`, `mise run smoke` and `mise exec -- cargo check --locked --manifest-path shim/Cargo.toml` passed before and after. The test graph grew from 552 to 555 successful steps.
- `mise run ci-windows` on macOS passed 36 tests before and 38 after. Windows itself runs in GitHub Actions.
- `mise exec -- zig fmt --check build.zig src` reported the same unrelated formatting in `build.zig`, `src/frontend_cache.zig` and `src/codegen/atomics.zig` both times. The pinned nightly lacked rustfmt and Clippy. No tools or dependencies were added.
