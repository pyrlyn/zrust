---
status: in progress
priority: P0
complexity: 3
readiness: 85%
agent: Anthropic / claude-opus-5-5
---

# T45. Where a repeated debug edit spends its time, to the first working result

The goal of the debug-through-ZJIT plan is a repeated rust-analyzer edit at 3 s p50 and 5 s p95 or less, counted
until the edited program works, not until Cargo finishes. This task measures the parts of that time separately
(Cargo, rustc's frontend, ZRMIR and zjit, the link, loading and the first run), finds the work a debug edit does
not need and removes what ZRust owns.

Done means a report in `docs/perf/t45/` with the split, raw rows and commands, at least 20 alternating rounds of the
main scenario, and a change for each part ZRust can shorten, with its A/B.

## Plan

1. Split one body edit of rust-analyzer `ab4c80c` (debug, `-j16`, ZRust from main): Cargo's own time, each rustc
   run (a `RUSTC_WRAPPER` that times them and asks the `rust_analyzer` crates for `-Ztime-passes`), and the first
   run of the result, then a second run of the same file.
2. Compare the ordinary executable with JIT mode (`zrust-jit-ld`, T41/T44), which writes a launcher and maps the program objects
   in memory, over 20 alternating rounds.
3. Write `docs/perf/t45/first-result.md` with the split, the rows and the commands.
4. Debug the result under LLDB in both modes; fix what keeps a JIT-mode program from being debugged the way Cargo
   leaves it (`zrust-jit target/debug/<program>`).
5. Follow-ups from what the split shows, each with an A/B.
   - The native runner's in-memory link, the largest part ZRust owns in the T46 split (268 ms): presized symbol
     tables, inputs mapped, parsed and their names hashed on several threads, sections copied and relocated on them.
     A/B of the old and new runner on one build, and through `scripts/bench_lsp.py --native-base`
     (`docs/perf/t45/runner-link.md`).
