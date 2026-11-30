# Roadmap

Approved work that is not in `plan/` yet. Phases and their exit criteria are defined in [`docs/AGENT_PROMPT.md`](docs/AGENT_PROMPT.md) §9.

- **Phase A7 — real-world semantics**, the part after the first four (what the std test programs need, unwinding,
  attributes, and debug info): the rustc UI subset (`tests/ui-subset.txt`) with its runner, at a 90% pass rate.
- **Phase A8 — crates and performance.** `zrust cargo build` on serde, regex and ripgrep (tokio builds and passes its tests since T17, `docs/BENCH_TOKIO.md`); incremental work products; the number of codegen
  threads taken from rustc's jobserver.
- **A binary encoding of ZRMIR.** After T15, decoding JSON is a third of the time the code generator spends on an
  unoptimized codegen unit, and the shim spends three times longer writing it than rustc's front end spends on the
  crate (the numbers are in `plan/README.md`).
- **More of the unoptimized build on zjit** (T18 and T20, `docs/ZJIT.md`): 90% of tokio's units are on zjit. What
  keeps the rest on LLVM needs zjit itself first: atomic instructions, thread-local storage (TLS sections and access
  sequences), integer-and-float register pairs in `cast` pass modes, and SIMD vectors.
