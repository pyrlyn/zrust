---
status: in progress
priority: P0
complexity: 3
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T42. Strict ZJIT for debug builds, release unchanged

Debug, run and test builds should go through zjit alone: a unit zjit cannot compile is an error naming the crate,
the unit and the reason, never a silent fallback to LLVM. Release builds keep the optimized LLVM path and do not
use zjit. Until Tokio and rust-analyzer build without a refusal (T43), the strict path is opt-in behind a flag; it
becomes the default after that.

Done means: a `ZRUST_BACKEND` value that makes debug crates strict and leaves release crates as they are today;
crates a dev profile builds with an opt level (rust-analyzer sets `opt-level = 3` for eight packages) compiled by
zjit unoptimized, with a warning naming them; tests for both sides; LTO behaviour unchanged.

## Plan

1. `ZRUST_BACKEND=zjit-debug`, read by the shim. Cargo does not tell rustc the profile, so a crate counts as debug
   when it is built with debug assertions: on in the dev and test profiles and their per-package overrides, off in
   release, bench and release build scripts. A debug crate's `zrust-codegen` runs with `ZRUST_BACKEND=zjit`; any
   other crate's with `auto`, as today. A debug crate that asks for an opt level is encoded with `opt_level: none`
   and warned about once.
2. The error for a refused unit names the crate.
3. Tests (`build.zig`): a debug crate with a refusal fails and names crate, unit and reason; the same crate with `-O`
   (no debug assertions) builds through LLVM; `-O -C debug-assertions` builds with zjit and warns; `-C lto=fat`
   gives the same error under `zjit-debug` and `auto`.
4. Docs: `docs/ZJIT.md` (the table of values), the driver's help text.

## Review plan for #81

Exercise Cargo profile directories with inverted assertions, package overrides and a refusal.
Use the resolved provider for incremental identity. Verify native and LLVM audit counts separately.
