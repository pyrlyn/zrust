# T45. Done

Merged as ec31b88 (#91) and ad44d10 (#99). The goal, 3 s p50 and 5 s p95 from an edit of rust-analyzer to the edited
program at work, is met: **2.53 s and 2.61 s** to the first checked LSP answer, against 5.84 and 6.99 s with the stock
nightly ([rows and commands](../../docs/perf/t45/runner-link.md)).

| Condition | Evidence |
| --- | --- |
| The time split by part, raw rows, commands | [first-result.md](../../docs/perf/t45/first-result.md) and the `.tsv` files beside it |
| At least 20 alternating rounds of the main scenario | 20 rounds of `body-aot-jit.tsv`, 20 body edits of `runner-lsp.csv` |
| A change with its A/B for each part ZRust can shorten | the first run, by JIT mode: 2.73 to 0.37 s at the median; the runner's link, by threads and tables sized once: 0.304 to 0.154 s for `--version`. ZRust's other parts of the edit were 40 ms and 37 ms and were left alone |
| LLDB in both modes | breakpoint and source frames in both. JIT mode needed a fix to find the manifest of a launcher Cargo has copied |

Left open: a JIT-mode start under LLDB takes about 40 s against 4 to 7 s for an executable, one debugger stop for each
registered object. Showing LLDB one module is a change of its own.
