---
status: in progress
priority: P0
complexity: 3
readiness: 10%
agent: Claude Code / claude-fable-5-2
---

# T47.1. Reproducible cold A/B and its breakdown

Repeat the cold start of T46 in alternating order for the stock nightly and the native runner and say which work is
mandatory before the first correct response: units, critical path, host tools, build scripts, frontend, ZRMIR,
ZJIT, link and initialization. Add a cross-file go-to-definition in the real workspace and the time until the
server reports it is fully ready, apart from the syntax request.

Check: one command writes the raw rows, medians and p95 from a pinned checkout.
