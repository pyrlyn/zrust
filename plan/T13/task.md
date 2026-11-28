---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T13. Phase A7, part 3: function and argument attributes

The third part of phase A7. After T12 a program compiles and runs, but its LLVM IR says almost nothing beyond how
values are passed: no `nounwind`, no `uwtable`, no frame pointers, no inlining hints, no `noundef` or `noalias`. The
`-O` pipelines optimize far less than they do for rustc's own LLVM backend, a backtrace has no frames to walk, and
`#[link_section]`, `#[used]`, `#[cold]`, `#[inline]` and `#[target_feature]` are dropped without a word.

Done means the code generator sets what rustc's LLVM backend sets, from the same facts:

- on functions and declarations: `nounwind`, `noreturn`, `uwtable`, `"frame-pointer"`, `"probe-stack"`,
  `"target-cpu"`, `"target-features"`, the inlining attributes, `cold`, `optnone`, `optsize`, `minsize`, the
  allocator attributes, `unnamed_addr`, `dso_local`, the link section and the alignment;
- on arguments and results, at a function and at a call: `align` always, and when optimizing `noundef`, `nonnull`,
  `noalias`, `readonly`, `writable`, `nofree`, `captures`, `dereferenceable`, `range`, `dead_on_unwind` and
  `dead_on_return`; the attributes of a `cast` pass mode;
- on calls: `nounwind`, `noreturn`, and `cold` in cleanup blocks;
- on statics: the link section, `llvm.used` and `llvm.compiler.used`, `dso_local`;
- on the module: the "PIC Level", "PIE Level", "uwtable" and "frame-pointer" flags;
- on the C `main` and on the allocator's functions: what rustc gives them.

ZRMIR carries the facts only rustc knows (the attributes of an item, the options of the session); which LLVM
attribute follows from them is decided in Zig.

Check: `zig build test --summary all` passes with the new programs of `tests/run-pass`, each built by stock rustc and by zrust (plain and `-O`) with the same output, and the IR of a probe program names the same attributes as rustc's.

## Execution plan

1. ZRMIR 7 (`src/zrmir/schema.zig`, `shim/src/zrmir.rs`, `shim/src/encode.rs`, `src/zrmir/validate.zig`,
   `src/zrmir/tests.zig`, `docs/ZRMIR.md`):
   - module: `unwind_tables`, `frame_pointer`, `stack_probes`, `no_redzone`, `needs_plt`, `all_executable`,
     `direct_access_external_data`; target: `is_like_darwin`;
   - a table `fn_attrs` of what rustc's `codegen_instance_attrs` says about an instance, named by every function
     symbol: `inline`, `requires_inline`, `optimize`, flags, target features, alignment, link section;
   - statics: `link_section`, `used`;
   - blocks: `cleanup`;
   - the `cast` pass mode: `attrs`.
2. Code generator:
   - `src/codegen/abi.zig`: the attributes of arguments and results at functions and calls, `nounwind`, `noreturn`;
   - `src/codegen/attributes.zig` (new): the attributes of a function from its `fn_attrs` and the session, the
     mapping of Rust target features to LLVM's, `dso_local`, the module flags, the used lists;
   - `src/codegen/module.zig`, `globals.zig`, `shims.zig`, `function.zig`, `intrinsics.zig`: apply them at
     definitions, statics, the C `main`, the allocator's functions, `__rust_try` and calls in cleanup blocks.
3. Tests in `tests/run-pass`: programs whose behaviour depends on the attributes (a backtrace through frames, a
   symbol in a named section, `#[used]`, `#[target_feature]`, `#[cold]` and `#[inline]` items, references and
   slices across calls under `-O`).
4. Compare the IR of a probe program with stock rustc's (`--emit=llvm-ir`), plain and `-O`; write the differences
   that remain into the known gaps.
5. Docs: `docs/ZRMIR.md` (version 7), `README.md`, `plan/README.md`.

## Out of scope

- Naked functions and `#[instruction_set]`: a naked function is global assembly, which is not supported yet, and
  the instruction sets belong to 32-bit ARM, which is not a supported architecture.
- What only a session flag of rustc's LLVM backend asks for: sanitizers, the stack protector, branch protection,
  `-Z` instrumentation, patchable function entries, `tune-cpu`.
- Metadata on loads and stores (`!range`, `!nonnull`, `!noundef`) and `assume`s: not attributes.
- Debug info and the rustc UI subset: the next parts of A7.
