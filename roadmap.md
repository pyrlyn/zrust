# Roadmap

Approved work that is not in `plan/` yet. Phases and their exit criteria are defined in [`docs/AGENT_PROMPT.md`](docs/AGENT_PROMPT.md) §9.

- **Phase A7 — real-world semantics**, the part after the first four (what the std test programs need, unwinding,
  attributes, and debug info): the rustc UI subset (`tests/ui-subset.txt`) with its runner, at a 90% pass rate.
- **Phase A8 — crates and performance.** `zrust cargo build` on serde, regex and ripgrep (tokio builds and passes its tests since T17, `docs/BENCH_TOKIO.md`); incremental work products; the number of codegen
  threads taken from rustc's jobserver.
- **A binary encoding of ZRMIR.** After T15, decoding JSON is a third of the time the code generator spends on an
  unoptimized codegen unit, and the shim spends three times longer writing it than rustc's front end spends on the
  crate (the numbers are in `plan/README.md`).
- **More of the unoptimized build on zjit** (T18 put units on zjit where it can, `docs/ZJIT.md`). zjit needs, in
  zjit itself: unwind tables (compact unwind and `.eh_frame`), indirect calls, two-register returns, the `x8` result
  pointer on AArch64, stack-passed arguments, and DWARF line tables; zrust then lowers what they allow.
