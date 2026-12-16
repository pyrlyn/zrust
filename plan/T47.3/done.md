# T47.3. Accelerate what the cold profile shows

Three changes with a measured gain, all in native dev builds through `zrust cargo`:

- rustc gets 8 frontend threads for a crate of the target without an incremental session, one for a crate with one,
  and the shim encodes units on the same threads;
- the shim asks rustc's collector queries on all threads before the collector walks the graph on few;
- proc macros of a prepared set are mapped once while it is put in place, so rustc does not wait for the system to
  examine them one by one.

The best cold start went from 8.12 to 4.46 s at the median, the one from sources from 36.75 to 22.97 s. **The goal of
3 s is not reached**: the frontend over the edited package, the install and the launch alone take about 2.7 s. The
results have the rows, three changes that were dropped for lack of a gain, the limit and the change of architecture
the next step needs ([results](../../docs/perf/t47/results.md)).

Checked with `mise run ci` on Apple Silicon and the new `test-parallel-frontend`: one and eight threads come to the
same objects, the same reuse in the next session and the same errors. Every measured row has zero LLVM backend
counters, and no installed program has an ORC symbol.
