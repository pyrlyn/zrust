---
status: in progress
priority: P2
complexity: 3
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.4. Variant names once for a module in the binary form

The binary form of ZRMIR, which a build streams from the shim to `zrust-codegen`, writes the name of an enum's variant at every use. The research report put those names at a third of the stream (30 of the 89 MB of tokio's largest unit, about 180 of the 550 MB of its clean test build): bytes the shim builds and hashes into a buffer, the pipe carries, and the code generator keeps in memory for as long as it compiles the unit.

Done means: a variant is written as a number, and its name once for a module, where the module first uses it. The format must not come to depend on the order in which the two declarations of the data model (`shim/src/zrmir.rs`, `src/zrmir/schema.zig`) list their variants: a disagreement there has to stay impossible or be an error, never a wrong variant. The data model and the JSON form do not change; the format version does.

Check: `zig build test` passes, with unit tests on both sides for the numbering (first use named, later uses one byte, every enum numbered on its own, numbers start again in the next module) and for what the reader refuses (a number not given yet, a variant named under another enum, an unknown name, a name given twice); the object files of a clean tokio test build are byte-identical to main's; the stream, the CPU time and the peak RSS of both halves are measured against main as the baseline is.

## Execution plan

1. `src/zrmir/binary.zig`: collect the enums and tagged unions `schema.Module` reaches at compile time, with a compile error if two share a name or one sets the values of its variants; a `Numbering` the reader and the writer both keep; `Reader.tag` and `Writer.tag` on top of it.
2. `shim/src/binary.rs`: the same numbering in the serde serializer, by the names serde hands over (`FxHashMap` from `rustc_data_structures`, no new dependency).
3. Version 10 in `shim/src/zrmir.rs`, `src/zrmir/schema.zig` and the test modules.
4. Unit tests: the bytes of small sequences on both sides, which must agree; every refusal of the reader.
5. Verify: capture the streams of a clean tokio test build with main and with this, compare their sizes and the objects they compile to; `zrust-codegen --check` on every captured module, which proves the two writers agree; replay the code generator, `rt_common` under rustc and the whole build, main against this, alternating, median of 3.
6. Docs: `docs/ZRMIR.md` §1.3 and §10, `docs/BENCH_TOKIO.md`.

Out of scope: the two other parts of the compact form the research report lists, which change the data model and the JSON form with it: a subprogram's linkage name as a reference to its symbol, and no placeholder for a type's name.
