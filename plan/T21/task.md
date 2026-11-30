---
status: done
priority: P1
complexity: 2
readiness: 100%
agent: Grok Bot
---

# T21. Every zjit refusal of a unit, and a coverage script

The first step towards the rest of the unoptimized build on zjit (`roadmap.md`): `ZRUST_ZJIT_VERBOSE=1` names only
the first construct zjit refuses in a unit, so it cannot say how many units a feature of zjit would move, or which
units have more than one thing in the way.

1. `ZRUST_ZJIT_VERBOSE=2`: the lowering goes on past a refusal and lists every refusal of a unit zjit refused, with
   its function or static, block and statement, source position and a short excerpt of the ZRMIR it is about. The
   first line of each unit stays as at level 1; without the variable nothing changes.
2. `scripts/zjit_coverage.py`: from such a log, the units on zjit and on LLVM, the first refusals by reason, and from
   level 2 every refusal by reason, the units with more than one reason, and the units each reason alone keeps on
   LLVM.
3. A test that the report lists every refusal of a program with several, and that the script counts them.

Done means: `zig build test` is green, CI passes, and tokio's test build is measured with the report. No construct
zjit refuses is lowered in this task.
