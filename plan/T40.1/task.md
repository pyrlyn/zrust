---
status: in progress
priority: P1
complexity: 3
readiness: 90%
agent: Anthropic / claude-opus-5-5
---

# T40.1. Remember cache salts

A warm auto fallback hit loaded the LLVM half only to read the LLVM version for its salt (about 17 ms of a 27 ms
hit), and every cached process hashed the 3 MB executable. Done means both salts are recalled from the cache while
the files they were computed from are unchanged, with the same keys as before, and with no hit after any of those
files changes.

Execution plan:

1. `src/object_cache.zig`: `Stamp` (inode, size, mtime, ctime), `Question`, and memo entries with a check
   (`Cache.recall`, `Cache.remember`).
2. `src/codegen/macho_dylib.zig`, `src/codegen/llvm_library.zig`: read the LLVM half's load commands and predict
   the files dyld maps for its `@rpath` libraries (`foresee`), macOS only.
3. `src/codegen_main.zig`: recall the process salt and the auto LLVM salt; remember them only when the files are
   unchanged, older than two seconds, no `DYLD_` variable is set, and the loaded images confirm the prediction.
4. `tests/support/salt-memo.sh`: fresh files, `DYLD_`, replaced library, re-signed executable.

Check: `zig build test`, `zig build test-salt-memo`, and the A/B in `docs/perf/t40/README.md`.
