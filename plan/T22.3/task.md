---
status: in progress
priority: P2
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.3. What the object cache waits for

`ZRUST_OBJECT_CACHE` saved CPU and no time: replaying the 274 code generator runs of a clean tokio test build took 15.7 s without the cache, 30.9 s storing into an empty one and 12.4 s taking every object from it, for 17.7, 21.5 and 4.8 CPU s. Something in it waited, and that had to be found before the cache is worth turning on.

Done means: what the wall time goes to is measured and written down, and what the cache itself adds is removed where that is safe: objects go into and out of the cache as copy-on-write clones where the file system makes those, and the cache is walked for trimming once in a while instead of by every process that stored.

Check: `zig build test` passes, with unit tests for clones (the entry and the object are files of their own, an object from the cache is dated now, storing a key again replaces its entry) and for the interval between trims; the objects of the 274 replayed runs are byte-identical to main's without a cache, with an empty one and with a warm one.

## Execution plan

1. Measure: the replay with no cache, an empty cache and a warm one; a sample of a storing run; the same file operations outside zrust.
2. `src/object_cache.zig`: `cloneFile` (clonefile(2) on macOS, unavailable elsewhere), used by `store` and `fetch` with the copy as the fallback. A clone carries the times of its source, so the object taken is dated after it is cloned.
3. `src/object_cache.zig`: `trimIfDue`, which trims unless a process did within `trim_interval_s`, by the time of a stamp file in the cache; `src/codegen_main.zig` calls it in place of `trim`.
4. Unit tests for both, and a compile of the tests for Windows and Linux, where the clone is unavailable.
5. Verify: the replay again, main against this, alternating; the objects of every run compared with main's in the three modes; a storing run against a cache of 35,000 entries.
6. Docs: `docs/ZRMIR.md` §8.1, `docs/BENCH_TOKIO.md`; the cost of loading libLLVM in every process goes to `ideas.md`.

Out of scope: the 20 ms every `zrust-codegen` process spends loading libLLVM, which is what a build from a warm cache now mostly waits for. It is a change to how the code generator is linked, written up in `ideas.md`.
