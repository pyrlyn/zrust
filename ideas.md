# Ideas

Not approved yet. Nothing here moves to `roadmap.md` or `plan/` without the owner's approval.

- **Rust-to-Rust printer** (`zrust build --emit=rust-mir`): write monomorphized MIR back out as low-level compilable Rust, as a debugging aid and a differential oracle. Described as optional in `docs/AGENT_PROMPT.md` §9; possible any time after phase A5.
- **In-process codegen** through a C ABI instead of a subprocess per CGU. Only viable if the Zig side stops loading libLLVM (emits bitcode itself) or the two LLVM versions match (`docs/AGENT_PROMPT.md` §3).
- **Track B**: a from-scratch frontend in Zig that also produces ZRMIR (`docs/PLAN.md` §4).
- **A build from a warm object cache without LLVM.** The keys of the object cache include the version of the LLVM that is loaded, so `zrust-codegen` loads its LLVM half at startup whenever `ZRUST_OBJECT_CACHE` is set, even when every module is then copied out of the cache (`docs/ZRMIR.md` §8.2). Leaving the library unloaded until a module misses needs another way to notice a libLLVM that was replaced in place, which is what the version in the key is for: the bytes of the half that links it are in the key already, the bytes of libLLVM are not.
- **Atomic helpers without LLVM.** The object of the atomic helpers is written with LLVM, which is why 170 of the 274 `zrust-codegen` launches of a clean tokio test build load it although LLVM compiles a module in only 61. If zjit compiled atomics itself, or wrote the helpers, those launches would not load LLVM either (`docs/BENCH_TOKIO.md`, "LLVM on demand").
