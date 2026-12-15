---
status: in progress
priority: P0
complexity: 3
readiness: 60%
agent: Anthropic / claude-opus-5-5
---

# T43.6. The loader's initializers: statics in `__mod_init_func` and `.init_array`

Part of T43. "the static `_` in the section `_`" keeps 14 rust-analyzer units of 6 crates (base_db, hir_def,
hir_expand, hir_ty, ide_db, span) on LLVM: every one is a `ctor` static in `__DATA,__mod_init_func,mod_init_funcs`.
Done means zjit writes an array of function pointers in the initializer section of the target (Mach-O
`__mod_init_func`, ELF `.init_array`), the loader runs them before `main` as with stock rustc, and anything else in
such a section, or any other named section, stays refused.

Execution plan:

1. pyrlyn/zjit: `object.SectionKind.init_array` (ELF `SHT_INIT_ARRAY`, Mach-O `S_MOD_INIT_FUNC_POINTERS`), with a
   layout test.
2. `src/codegen/zjit.zig`: `isInitializerSection` and `Unit.initializers`; such a static needs no retention of its own
   (`#[used]` is linker retention on ELF), since every linker keeps these sections whole.
3. `tests/run-pass/initializers.rs` (`zjit: strict`) and `tests/zjit-refusals/initializer_data.rs`; pin zjit.

Check: `mise run ci`; rust-analyzer's refusal report loses the section reason.
