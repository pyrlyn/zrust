---
title: "Running the ZRust tokio benchmark with zbmk"
tags:
  - zrust
  - guide
---

# Running the ZRust tokio benchmark with zbmk

The published tokio comparison in [`docs/BENCH_TOKIO.md`](../BENCH_TOKIO.md) still
comes from [`scripts/bench_tokio.py`](../../scripts/bench_tokio.py). This document
is the **zbmk** path: the same clean `cargo test -p tokio --features full --lib
--tests --no-run` command is run once per variant by
[zbmk](https://github.com/pyrlyn/zbmk) and the JSON report is drawn by
[pyrlyn-charts](https://github.com/pyrlyn/benchcharts).

zbmk is not released as a tagged install yet, so this repository pins git revision
`985d0db469eb583807146893c127b0f641b2f8ae` and installs it into `.tools/bin` (gitignored). pyrlyn-charts is pinned
to `185ae4578c3ce4db594e1494c71e60ecb1d8e8eb` (the merge commit of pyrlyn/benchcharts#1). **TODO:** switch both
pins to `v0.1.0` once those tags exist. The pins live in
[`scripts/zbmk_bench.py`](../../scripts/zbmk_bench.py).

## How it works

- [`suites/tokio.toml`](../../suites/tokio.toml) declares three `cli` runtimes:
  `zrust`, `stock` (rustc 1.100.0) and `nightly` (the pin in `rust-toolchain.toml`).
  The single benchmark is one clean tokio test build. zbmk's own `--runs` /
  suite `runs` is the repetition (default 3, no warm-ups, matching the document).
- [`scripts/zbmk_tokio_once.py`](../../scripts/zbmk_tokio_once.py) is a thin
  wrapper around `bench_tokio.py`: it prepares the same `RUSTC` / environment as
  that script and runs one build, then deletes the target directory (set
  `ZBMK_TOKIO_KEEP_TARGET=1` to keep it).
- [`suites/smoke.toml`](../../suites/smoke.toml) is a tiny portable `/bin/sh` loop
  used only to check that zbmk and pyrlyn-charts are wired up. It does **not**
  build tokio.
- `mise run bench` runs the suite and copies the JSON report to
  `zbmk-report.json` in this directory. `mise run bench-charts` draws SVG into
  `charts/` beside it with `--ours zrust`. Both are made by a run and are not in the
  repository.

## Run

```sh
# Built ZRust (`zig-out/bin/zrust-rustc`) and a tokio checkout at the pin in
# docs/BENCH_TOKIO.md are required for the real suite, not for smoke.
export ZBMK_TOKIO=/path/to/tokio
export ZBMK_TOKIO_OUT="$PWD/.tools/tokio-out"
mise run bench
mise run bench-charts
```

The existing `mise run bench-tokio -- --tokio <clone> --out <dir>` command is
unchanged. Set `ZBMK_BIN` to a zbmk executable of the pinned revision to skip
`cargo install`.

## Disable

The existing `scripts/bench_tokio.py` path is unchanged. To skip zbmk, do not
run the `bench` / `bench-charts` tasks (the older `bench-tokio` task still
runs the original script). To run only ZRust, pass `-- --runtime zrust`. To
take a runtime out of the suite file, set `status = "unavailable"` on it.

## Test

```sh
python3 -m unittest discover -s scripts -p 'test_zbmk*.py'
python3 scripts/zbmk_bench.py validate
python3 scripts/zbmk_bench.py smoke
```

`validate` only parses the suite files. `smoke` does not build tokio and does
not overwrite published data. Do not run the full `tokio` suite as a smoke
test: one clean build is tens of seconds to minutes and needs a tokio checkout.

## Limitations

- Official tokio numbers have not been re-collected with zbmk in this change;
  `docs/BENCH_TOKIO.md` remains the published comparison.
- zbmk measures process wall time, CPU and peak RSS. `bench_tokio.py` also
  records target-directory peak/final size, file counts and optional test-binary
  runs; those are not in a zbmk invoke report.
- Variants that change what is built (`zrust-debug-speed`, `zrust-harness`,
  `zrust-jit`, …) are not in the default suite. They can be added later, or
  still run with `scripts/bench_tokio.py`.
- GitHub Actions in the pyrlyn organisation is blocked by billing; no new CI
  job is added.
