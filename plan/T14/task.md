---
status: in progress
priority: P0
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T14. Phase A7, part 4: debug info (DWARF line tables)

The fourth part of phase A7. After T13 a program built with `-g` carries no debug info of its own: a backtrace
names the functions of the program without files and lines, a debugger cannot step through its source, and a
profiler attributes every sample to a symbol and nothing finer.

Done means that under `-C debuginfo` (`line-tables-only`, `limited`, `full`, and so `-g`) the code generator emits
what rustc's LLVM backend emits for line tables, from the same facts:

- a compile unit per module, with rustc's name, producer, directory and emission kind, and the "Dwarf Version" and
  "Debug Info Version" module flags;
- a file per source file, with the directory and the checksum rustc gives it;
- a subprogram per function: its name with its generic arguments, its linkage name, its namespace, the line of its
  definition, whether it is local to the unit and whether it returns;
- a location on every instruction that comes from a statement or a terminator: the line and the column rustc's
  backend uses (a macro collapsed to its call site), in the scope of the function, or of the function MIR inlining
  took the code from, with the chain of call sites it was inlined at;
- a location on what the code generator adds to a function (landing pads, the pad that ends the program), as rustc
  places it.

ZRMIR carries the facts only rustc knows (the level, the files, the subprograms, the source scopes of a body and
the scope of every statement); which metadata follows from them is decided in Zig.

Check: `zig build test --summary all` passes with a new program of `tests/run-pass` that prints the lines of its own backtrace, built with `-g` by stock rustc and by zrust (plain and `-O`) with the same output, and the line table of a probe program (`llvm-dwarfdump --debug-line`) names the same lines per function as rustc's.

## Execution plan

1. ZRMIR 8 (`src/zrmir/schema.zig`, `shim/src/zrmir.rs`, `shim/src/encode.rs`, `src/zrmir/validate.zig`,
   `src/zrmir/tests.zig`, `docs/ZRMIR.md`):
   - module: `debug` (level, DWARF version, producer, the unit's name and directory), absent without debug info;
   - `files`: a name, a directory and a checksum instead of a name;
   - spans: columns counted as rustc's debug info counts them, line `0` for a span that is nowhere;
   - the tables `subprograms` and `namespaces`, named by a function and by a scope that was inlined;
   - a call: where the call itself is written (`fn_span`), which is where rustc's backend places the instruction;
   - bodies: `scopes` (parent, span, what was inlined and where), and the scope of every statement and terminator;
     the span of a statement is the one debug info uses (`walk_chain_collapsed`).
2. Code generator, `src/codegen/debuginfo.zig` (new): the compile unit, files, namespaces and subprograms through
   LLVM's `DIBuilder`, the scopes of a function, the location set before each statement and terminator; applied in
   `module.zig` and `function.zig`.
3. A test in `tests/run-pass`: a chain of calls, one of them inlined, that prints the lines of its own frames from
   `std::backtrace`.
4. Compare the line table of a probe program with stock rustc's; write the differences that remain into the known
   gaps.
5. Docs: `docs/ZRMIR.md` (version 8), `README.md`, `plan/README.md`.

## Out of scope

- Variables, types, lexical blocks, template parameters, methods as members of their types, vtables and statics:
  what `limited` and `full` add to line tables. They build as `line-tables-only` does, with a full compile unit.
- Split DWARF (`.dwo`), CodeView and PDB, `-Z embed-source`, `-Z debuginfo-for-profiling`, the
  `.debug_gdb_scripts` section, compressed debug sections.
- The rustc UI subset: the next part of A7.
