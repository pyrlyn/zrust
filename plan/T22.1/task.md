---
status: in progress
priority: P1
complexity: 4
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T22.1. Build zjit's IR directly, without text

The zjit code generator wrote each MIR body as zjit's text IR and had zjit parse it back. On tokio's largest test crate (`rt_common`) the parser was 41% of the code generator's busy time and writing the text a good part of another 13%. zjit has a builder for the same IR (`ir.Func`: `addBlock`, `emit`, `addSlot`, `symbol`, `addLoc`), so the text is not needed.

Done means: `src/codegen/zjit/body.zig` builds the `ir.Func` of a body through that builder and `src/codegen/zjit.zig` hands it to `Module.addFunc`; no text is written or parsed for a body. The objects are byte for byte what the text path made, the same functions are refused, and a failure still quotes the IR as text. The code generator's CPU time on the replayed tokio units is measured before and after.

Check: `zig build test` passes, with unit tests of the new parts (`Blocks`, `personalityFirst`, `Access`, `Ref`); the objects of every code generator run of a clean tokio test build (274 runs) are byte-identical to main's.

## Execution plan

1. `src/codegen/zjit/body.zig`: `Body` holds an `ir.Func` in place of a text buffer. Every instruction is an `ir.Op` given to `Func.emit`; slots, symbols and source positions go through `addSlot`, `symbol` and `addLoc`.
2. Jumps: a block may be jumped to before it is written, so a jump holds a reference (`Ref`: label, MIR block or landing pad, and an index) until the body is done. `Blocks` gives each reference its block as it is written, and `Blocks.resolve` rewrites the jumps. Blocks stay in the order they are written, as the text had them.
3. Parity with the parser: the personality routine is the first symbol (`personalityFirst`); what the text could not hold (a displacement outside 32 bits, a slot of 4 GiB, more registers than `max_text_vregs`, a jump to a block never written) is recorded (`Rejection`) and reported as before.
4. `src/codegen/zjit.zig`: `function` defines the built `Func` (`defineFunc`); `define` keeps the text path for the two shims; `compileFailed` prints a built function only when a failure quotes it.
5. Verify: replay every captured code generator run of a tokio test build with main's build and this one, compare the objects, measure CPU and peak RSS (alternating, median of 3); then the clean tokio build and `rt_common` through rustc.
6. Docs: `docs/ZJIT.md` (how a body is lowered, memory of a unit), `docs/BENCH_TOKIO.md` (profile of the code generator).

Out of scope: the two shims, which stay text; lifting the refusals of symbol names and source paths the text cannot hold (`Unit.named`, `checkPath`), which would change which units zjit compiles.
