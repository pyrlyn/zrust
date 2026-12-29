# T40.1. Remember cache salts

Merged in [#74](https://github.com/pyrlyn/zrust/pull/74) (`85635ca`). Both salts are recalled from the cache while their files are unchanged; the keys are
the same as before (`docs/ZRMIR.md` §8.1). A fallback hit went from 27.12 to 6.83 ms at the median
([A/B](../../docs/perf/t40/README.md)). The LLVM salt is remembered on macOS only, as planned.

Test: `tests/support/salt-memo.sh` (fresh files, `DYLD_` variables, a replaced library, a re-signed executable).
