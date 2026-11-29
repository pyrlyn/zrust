---
status: done
priority: P1
complexity: 3
readiness: 100%
agent: Grok Bot
---

# T17. Build tokio with ZRust and benchmark it against stock rustc

Build tokio's test targets (`cargo test -p tokio --features full --lib --tests --no-run`, tokio
`0dfdc6ac20029a0c0271626379504318d4f1c7f2`) with Cargo running `zrust rustc`, fix what ZRust refuses on the way,
and compare build time and target directory size with stock rustc 1.100.0 the way the earlier D2 benchmark did.

Done means the whole build succeeds, its test binaries pass, and `docs/BENCH_TOKIO.md` holds the numbers that
`scripts/bench_tokio.py` measured.

## Execution plan

1. `scripts/zrust-rustc`: a `RUSTC` for Cargo that runs `zig-out/bin/zrust rustc`.
2. Build tokio with `--keep-going`, group the refusals, fix them one construct at a time, each with a case in
   `tests/run-pass/tokio_needs.rs`.
3. `scripts/bench_tokio.py`: clean builds of every variant, interleaved, medians, sizes sampled during the build,
   the test binaries run after the last one.
4. `docs/BENCH_TOKIO.md` with the results.
