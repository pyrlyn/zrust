# T47.2. Install verified dependency units into an empty target

`zrust cargo prepare` keeps the compiled units of a build in a local store, and `zrust cargo build`, `run` and `test`
put them into an empty target directory, where Cargo confirms each one by a fingerprint of contents
([how it works](../../docs/CARGO_SETS.md)). Nothing changes without `ZRUST_CARGO_SETS`, and release and bench builds
never use a set.

rust-analyzer with one edited crate answers the editor after 8.96 s at the median and 11.89 s at the p95, with two
compilations left. With only third-party packages prepared it takes 32.27 s, against 38.12 s from sources in the same
rounds ([results](../../docs/perf/t47/results.md)). The goal of 3 s is not reached.

Checked with `tests/support/cargo-sets.sh`, part of `zig build test`: hits, an edited crate, changed lockfile,
features, flags, SDK, installation and build script input, and an LLVM artifact in place of a stored one. The test
fails when the key leaves out the lockfile, the flags or the installation, when hashes are not compared and when Cargo
goes by modification times. LLDB stopped at a breakpoint inside a dependency that came from the store.
