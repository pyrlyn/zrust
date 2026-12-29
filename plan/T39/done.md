# T39. Defer the LLVM identity in auto object caching

Merged in [#72](https://github.com/pyrlyn/zrust/pull/72) (`f7a7b93`). A native object has a key of its own, so a build whose units are all native does not
load LLVM for the cache. The second build of the CLI went from 286.8 to 269.0 ms
([rows](../../docs/perf/t39/README.md)).

Tests: `tests/support/cache-provider-segregation.sh` and `tests/support/native-cache-lone.sh`, cold and warm, with a
cached fallback object refused in strict mode. T40.1 later removed the cost of the LLVM identity from fallback hits
too.
