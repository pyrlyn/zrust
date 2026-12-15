---
status: in progress
priority: P0
complexity: 2
readiness: 60%
agent: Anthropic / claude-opus-5-5
---

# T43.10. Calls and signatures of more than 16 arguments in zjit

Part of T43. zjit took at most 16 arguments in a call or a signature, so rust-analyzer's `gen_lsp_types` constructors
(`CompletionItem::new` with 19 parameters, `TextDocumentClientCapabilities::new` with 32, `ServerCapabilities::new`
with 36) and two `project_model` functions fell back to LLVM: "a call or a signature with more arguments than zjit
takes" (4 refusals in 2 units, the last after T43.9). Done means zjit takes up to 64, ZRust pins that zjit, and tests
prove calls and signatures past 16 against stock rustc, with a refusal past 64.

Execution plan:

1. pyrlyn/zjit#128: `ir.max_args` 16 → 64, with a 40-argument ABI test against native code on every CI host.
2. `build.zig.zon`: pin the zjit merge that includes #128; `docs/ZJIT.md` pin paragraph.
3. `tests/run-pass/many_args.rs` (`zjit: strict`): an 18-parameter constructor of `Option`s (pairs, casts and
   indirect values on the stack), 20 scalars of both classes and several widths, and an `extern "C"` function of 20
   arguments called directly and through a pointer.
4. `tests/zjit-refusals/seventy_args.rs` with a `build.zig` step: 70 arguments are refused by name.
5. `tests/support/darwin-fixed-variadic.sh`: a C-variadic call with nine unnamed arguments was refused only because of
   the old limit (more than 16 - 8); it is now checked against Clang, and the cap control is 57 unnamed arguments.

Builds on T43.9 (#87, merged): the constructor passes `Option<(u8, u16)>` as a cast beside packed arguments.

Check: `mise run ci`; rust-analyzer measured with the combined compiler: 872 of 872 units (opt-level units excluded)
on zjit.
