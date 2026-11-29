---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T15. Fast debug builds: an optimized code generator and parallel codegen units

The owner asked for a debug build that takes seconds. Measured on the shim crate (2035 lines, 16 codegen units, 89 MB
of ZRMIR), the time does not go to LLVM: `zig build` installs a debug build of `zrust-codegen`, which spends up to
85% of a unit's time decoding JSON, and the shim runs one `zrust-codegen` process per unit, one after another. An
unoptimized LLVM run with its object file is about 0.05 s of a unit's 0.35 s.

Done means:

- `zig build` installs optimized binaries; a debug build of them is still one option away;
- one `zrust-codegen` process compiles every codegen unit of a crate, in parallel on the machine's cores, and
  reports every unit that failed, not just the first;
- the shim hands the units over in one call and holds no scheduling logic of its own;
- the pull request carries the timings before and after.

Check: `zig build test --summary all` passes, and the timings of the shim crate's units and of the test suite, before and after, are in the pull request.

## Execution plan

1. `build.zig`: the default of `-Doptimize` becomes `ReleaseSafe` (the safety checks stay: ZRMIR is input, and a
   check that fires is a diagnostic instead of undefined behaviour). Compare `ReleaseSafe` with `ReleaseFast` first.
2. `src/codegen_main.zig`: `--in` and `--out` take as many files as there are units; the units run as tasks of a
   `std.Io.Group` (the standard library's pool: one thread per core, the caller included), each with its own arena,
   LLVM context and target machine; what a unit has to say is printed in input order once all are done. Sequential
   when LLVM was built without threads (`LLVMIsMultithreaded`).
3. `src/codegen/target.zig`: LLVM's target registry is global and not synchronized, so the backends are registered
   once, before the tasks start.
4. `shim/src/backend.rs`: one `zrust-codegen` call with every unit; the failure message names the crate, the code
   generator names the units.
5. `build.zig` tests: the failing-codegen test follows the new message; the code generator reports every module of
   a call that fails, and refuses modules without an output each. That several modules compile in one call needs no
   test of its own: every program of `tests/run-pass` hands over two (the program and the allocator shim).
6. Measure: the shim crate's units (`--check` and compiling the ones that compile), a `tests/run-pass` program, the
   whole suite; before (the `main` build) and after.
7. Docs: `README.md` (building, usage), `docs/ZRMIR.md` if it describes the hand-over, `plan/README.md` (decisions,
   timings), `roadmap.md`.

## Out of scope

- A binary encoding of ZRMIR (on the roadmap): decoding JSON stays a third of a unit's time.
- A code generator on `pyrlyn/zjit` for unoptimized builds (on the roadmap): it has no object file output and
  compiles integer IR only, and LLVM is not where the time goes yet.
- rustc's jobserver: under Cargo the number of threads must come from it; that belongs to the Cargo work of A8.
