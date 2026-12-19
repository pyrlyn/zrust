# T59 closing report

No setting and no change of the processor slots gave a repeatable gain on rust-analyzer's cold strict debug build, so
nothing is proposed as a default.

- Compared `main`, the code generator's threads (`ZRUST_CODEGEN_THREADS` 16 and 4), and an opt-in prototype that lets
  `zrust-codegen` grow with jobserver tokens freed after it starts (`ZRUST_CODEGEN_GROW`, and the same build without
  it), up to five rounds each, alternated. Cold build medians stayed within 24.6–28.3 s, with spreads of 9–18 s; CPU
  medians were 185–191 s (rows 181–199 s), and the first answer after the build 0.37–0.45 s in all. Every cold row
  shared the machine with some other session's build tool or benchmark.
- Traced where the cold build waits: its critical path is 20 metadata links and 5 full links, so code generation of
  the middle libraries is off it; the encode-then-compile wait on the path belongs to the other agent's #131.
- The prototype grows where tokens free up (`hir_ty`'s code generator 3.41 s to 1.07 s in the traced builds) and moves
  no build time. It stays on branch `t59-grow-prototype` (`be98faa`): it changes files the other agent's open pull
  requests change.

Report and data: `docs/perf/t59/results.md`. Pull request: the draft from branch `t59-codegen-tokens`.

Checked with `python3 -B -m unittest test_bench_slots` (in `scripts/`), `python3 -B -m unittest tests/support/docs.py
-k local_links`, the strict native audit of every measured build (no unit on LLVM), and, on the prototype branch,
`tests/support/codegen-grow.sh` and `zig fmt --check`.
