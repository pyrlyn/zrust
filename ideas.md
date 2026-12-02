# Ideas

Not approved yet. Nothing here moves to `roadmap.md` or `plan/` without the owner's approval.

- **Rust-to-Rust printer** (`zrust build --emit=rust-mir`): write monomorphized MIR back out as low-level compilable Rust, as a debugging aid and a differential oracle. Described as optional in `docs/AGENT_PROMPT.md` §9; possible any time after phase A5.
- **In-process codegen** through a C ABI instead of a subprocess per CGU. Only viable if the Zig side stops loading libLLVM (emits bitcode itself) or the two LLVM versions match (`docs/AGENT_PROMPT.md` §3).
- **Track B**: a from-scratch frontend in Zig that also produces ZRMIR (`docs/PLAN.md` §4).
- **`zrust-codegen` without libLLVM at startup.** Every launch spends about 20 ms of CPU loading libLLVM (153 MB, 687 initializers), whether or not a unit goes to LLVM: 5.5 CPU s of a clean tokio test build (274 launches), and what a build that takes every object from the object cache mostly waits for (`docs/BENCH_TOKIO.md`, "What the object cache itself costs"). Ways: link LLVM statically (conda-forge ships the archives; a larger binary, and a C++ runtime to settle on Linux); keep the LLVM backend in a library of its own, loaded for the first unit zjit refuses; or a code generator with zjit alone that hands the units it refuses to a second process.
