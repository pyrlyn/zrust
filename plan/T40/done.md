# T40. Close the gap to Forge on debug builds: done

Each cost the profile confirmed is removed or measured as not removable, and rust-analyzer is benchmarked against
Forge and Cargo with stock LLVM.

| Condition | Evidence |
| --- | --- |
| A warm fallback hit loads LLVM only for its salt; a native hit hashes the executable | Removed in T40.1 (#74): 27.12 to 6.83 ms and 8.05 to 6.62 ms at the median ([A/B](../../docs/perf/t40/README.md)) |
| `codegen_crate` waits for `zrust-codegen` (T40.2) | Measured, kept: at most 7 to 12 ms of a body edit of 3.8 to 7.9 s, and 927 ms summed over the 240 crates of a clean build that run in parallel ([numbers](../../docs/perf/t40/wait-and-second-checkout.md)) |
| Benchmark of a large external workspace | rust-analyzer `ab4c80c` against nightly, Forge v0.2.0 and stable: clean, no-op, body edit (100 samples a tool), API edit ([table](../../docs/perf/t40/rust-analyzer.md)) |
| Second worktree, with and without the caches | 21.87 s without, 13.48 s with, five rounds at the median ([numbers](../../docs/perf/t40/wait-and-second-checkout.md)) |

T40.3 and T40.4 came out of that benchmark and have their own notes; T40.4 took the API edit from 6.75 to 3.89 s.

Not measured: Forge and Cargo with a second worktree. The last two measurements ran on a machine loaded by other
builds (load average 25 to 75), five rounds and eight edits, not the 20 the plan asked of the debug body edit; the
table against Forge has those.
