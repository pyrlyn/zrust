---
status: in progress
priority: P1
complexity: 4
readiness: 100%
agent: OpenAI / GPT-6
---

# T23. Check compiler correctness and repository workflows

Reproduce defects against the current main branch and fix each independently with a failing regression test.

## Execution plan

1. Record the build, test, smoke and formatting baseline with the pinned tools.
2. Compare driver, shim, code generators, test harness and scripts with their documented contracts and CI.
3. Reproduce each confirmed defect, fix its owning layer and rerun the affected tests.
4. Repeat the baseline checks and publish one pull request with the evidence and remaining gaps.
