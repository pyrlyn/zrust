# T42. Strict ZJIT for debug builds, release unchanged: done

Merged as PR #81 (`1988133`), behind `ZRUST_BACKEND=zjit-debug`; the default is still `auto`.

- The shim gives a debug crate's `zrust-codegen` `ZRUST_BACKEND=zjit-debug` and every other crate `llvm`, so release builds
  use no zjit and keep their `-C lto` refusal. The driver tells dev units of Cargo from their output directory
  (`ZRUST_DEV_UNIT`), so a dev profile's per-package `opt-level` does not turn them into release units; rustc run
  directly falls back on its opt level.
- A debug crate that asks for an opt level is encoded unoptimized and named on the standard error, past the
  `--cap-lints allow` Cargo gives dependencies.
- A refused unit fails the build with the crate, the unit, the function and the reason; strict debug also forbids
  generating or inspecting atomic helpers with LLVM. The effective provider is part of the incremental identity.

Checked with `zig build test-debug-backend`, `tests/support/debug-profiles.sh` and the atomic helper test,
`mise run ci` on macOS arm64 at `7043af7` (the PR merged with main `816d914`) and GitHub CI on ubuntu, macOS and
Windows at the same commit. On rust-analyzer (`-p syntax -p base-db`) the optimized dependencies compiled with zjit
and no `zrust-codegen` run loaded LLVM; the remaining refusals were T43's.
