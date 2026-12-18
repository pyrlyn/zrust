---
title: "Tokio test build after T33 landed on main"
tags:
  - zrust
  - research
---

# Tokio test build after T33 landed on main

One clean `cargo test -p tokio --features full --lib --tests --locked --no-run` with the compiler
at `cdfe7a0` (T35, which contains the merge of T33 and T34). This checks the T33 unit count on
that tree. It is not a timing run and not a claim that every Rust crate is native.

- tokio `0dfdc6ac20029a0c0271626379504318d4f1c7f2`, sources not modified
- `CARGO_INCREMENTAL=0`, one codegen worker, `ZRUST_BACKEND=auto`, `ZRUST_BACKEND_AUDIT=1`
- Apple M3 Max, `nightly-2026-11-24`
- the build exited 0

| invocations | units | native | cache | llvm_compile | llvm_helpers |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 271 | 1031 | 1031 | 0 | 0 | 0 |

No invocation compiled a unit with LLVM, loaded an LLVM helper, or reused a cached object.
`CARGO_INCREMENTAL=0` is why the cache column is zero; it is the setting of the T33 measurement,
not the default dev profile.

The same compiler then ran the 190 test binaries (`--skip fifo_multiple_writes`, eight threads).
1606 passed, 0 failed. `fifo_multiple_writes` was not run: it hangs on this machine under stock
rustc as well. This is one Tokio revision, not universal Rust support.
