---
status: in progress
priority: P0
complexity: 5
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T47.2. Install verified dependency units into an empty target

Keep compiled units in a local trusted store and install them into an empty target so that Cargo itself confirms
they are fresh. The key covers the lockfile, tool versions and contents, target and SDK, features, flags, backend
and ABI and build script inputs. Integrity is checked on install, stale sets are never used and misses say why.

Check: tests for a miss after a change of a dependency, features, toolchain or build script input, for a corrupt
file and for an LLVM artifact; the deps rows of the cold benchmark.
