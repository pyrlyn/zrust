---
status: in progress
priority: P2
complexity: 3
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.5. Mangled names once, and no placeholder for a type's name

The rest of the compact form the research report lists, after T22.4. Two names are in the stream that a build hands from the shim to `zrust-codegen` and need not be:

- A subprogram carries the mangled name of its function as text, although most subprograms are of a function the module defines or calls, whose symbol already has that name. The names are 270 bytes long on average, and the report counted every one about twice.
- Since #30 a build sends a placeholder, `<<zrust-type <id>>>`, in place of each type's name: about 20 bytes for a type, 3 to 4.5% of the stream, which say only what the position of the type says already.

Done means: a subprogram refers to the symbol of its name where the module has one and spells the name out otherwise; a build sends no name for a type, and `zrust-codegen` writes the placeholder itself where a message names the type, so that what the user reads does not change. The shim must not assume that a symbol and a subprogram of one instance have the same name: it compares them. This changes the data model and the JSON form, so the version becomes 11. Stacked on T22.4, which made it 10.

Check: `zig build test` passes, with unit tests for both forms of a linkage name (read, written in both encodings, a dangling symbol refused with its path) and for a type without a name (reported by its id, absent in the binary form); the test that no placeholder reaches the user still passes; the object files of a clean tokio test build are byte-identical to main's; the stream, the CPU time and the peak RSS of both halves are measured against main and against T22.4.

## Execution plan

1. `src/zrmir/schema.zig`: `LinkageName` (a symbol's id or the text), `Type.name` optional. `src/zrmir.zig`: `linkageName`, which gives the name either way, and `TypeLabel`, which formats a type for a message: its name, or the placeholder with its id.
2. `src/codegen/`: every message that names a type formats a `TypeLabel` (`typeLabel` of `Lowering` and of zjit's `Unit`), so nothing is printed for a type no message mentions; `debuginfo.zig` takes the linkage name through `linkageName`.
3. `shim/src/zrmir.rs`, `shim/src/encode.rs`: the same model; the linkage names are said after the last symbol of the module is known, by the symbol of the same instance when its name is the same; a build pushes the type for `deferred_names` and names nothing.
4. Version 11 on both sides and in the test modules; unit tests in `src/zrmir/tests.zig`.
5. Verify: capture the streams of a clean tokio test build, compare their sizes and the objects they compile to with main's and T22.4's; `zrust-codegen --check` on every captured module; replay the code generator, `rt_common` under rustc and the whole build, alternating, median of 3.
6. Docs: `docs/ZRMIR.md` (§2 `LinkageName`, §3 `name`, §9, §10), `docs/BENCH_TOKIO.md`.
7. End-to-end tests in `zig build test`, on `tests/run-pass/linkage_names.rs` with and without `-O`: the debug info LLVM writes against the object's symbols, both forms in the dump, the same objects with and without the names of types, and no placeholder in a build's stream.

Out of scope: writing a mangled name that is in the module once in fewer bytes (the names of a crate share long prefixes), and a table of symbols for the whole crate, which the report lists as candidate 7.
