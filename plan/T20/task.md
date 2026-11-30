---
status: done
priority: P1
complexity: 4
readiness: 100%
agent: Grok Bot
---

# T20. More of the unoptimized build on zjit

The roadmap item "more of the unoptimized build on zjit": T18 left most of tokio's units on LLVM, refused for
unwinding, pair returns, results in memory on AArch64, indirect calls, stack arguments, 128-bit integers and the
lack of line tables. The capabilities come first, in zjit itself, one pull request each, merged before zrust uses
them; zrust then bumps its pin of zjit and lowers what they allow.

1. In pyrlyn/zjit: indirect calls, pair results, results in memory (`x8` on AArch64, the hidden first argument on
   x86-64) and typed stack arguments; unwind tables (`.eh_frame` with LSDAs on ELF, compact unwind on Mach-O) with
   landing pads and personalities; DWARF line tables from source positions in the IR.
2. In zrust (`src/codegen/zjit`): landing pads for every call that may unwind (cleanup, terminate, `resume`,
   `catch_unwind`), `sret` and pair returns, calls through function pointers and vtables, stack arguments, 128-bit
   integers built from 64-bit halves and compiler-rt, line tables from MIR spans, and the intrinsics and places the
   newly compiled programs reach.
3. f16, f128 and thread-local storage if they are within reach; otherwise say why not.

Done means: every run-pass program zjit can compile alone is marked `zjit: strict`, `zig build test` is green, CI and
SonarCloud pass, and tokio's test build is measured again (units on zjit, wall and CPU time against LLVM alone and
stock rustc, interleaved, median of three).
