# T22.3. What the object cache waits for

Merged in [#37](https://github.com/pyrlyn/zrust/pull/37) (`6beae2b`).

- The wall time went to three things: copying every object twice under an on-access scanner, walking the whole cache in
  every process that stored, and loading libLLVM (`docs/BENCH_TOKIO.md`, "What the object cache itself costs").
- Objects go into and out of the cache as clones, with the copy as the fallback (`cloneFile`), and the cache is trimmed
  at most once a minute (`trimIfDue`, `src/object_cache.zig`). Storing the 274 replayed runs went from 30.9 to 16.9 s.
  A whole build does not show the gain.

Checked then: the objects of the 274 runs are byte-identical to main's in the three modes (with a warm cache, to what
main writes from its own). Hosted CI passed on Linux, macOS and Windows.

Loading libLLVM was left to [T22.6](../T22.6/task.md).
