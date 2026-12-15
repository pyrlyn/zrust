---
status: in progress
priority: P0
complexity: 5
readiness: 10%
agent: Claude Code / claude-fable-5-2
---

# T47. Start a large project cold in under three seconds

T46 measured one cold rust-analyzer start: 40.85 s to the checked LSP response, 40.24 s of it the build (240
compilations, 6,335 native units). The goal is under 3 s, then under 1 s, on Apple Silicon in strict debug through
ZJIT, with no LLVM backend and no ORC. Release and bench stay as they are, and target size is #51's subject.

Three scenarios are measured and never stand in for one another:

- **sources**: an empty target, dependencies downloaded, nothing compiled. Compares with the 40.85 s.
- **deps**: an empty target and a clean checkout with a separately prepared, verified set of compatible
  dependencies. The under-3-s goal applies here first. Third-party crates alone, and third-party crates plus
  workspace crates the change does not reach, are separate rows. The changed crate never has a ready artifact.
- **ready**: the whole project's result is reused. A control, not a cold build.

Done when every scenario has raw rows, a median and a p95 from a reproducible script, misses are proven after
changes of dependencies, features, toolchain and build script inputs, an LLVM artifact never hits, and whatever
misses the goal has a measured lower bound and the architecture change the next step needs.

## Execution plan

1. T47.1: the cold benchmark and breakdown (`scripts/`, `docs/perf/t47/`).
2. T47.2: the local store of verified dependency units, installed into an empty target for Cargo to confirm.
3. T47.3: accelerations the profile justifies.

Verify on the final revisions with the benchmark, the backend audit and CI.
