---
title: Native calls from interpreted rust-analyzer code
tags:
  - zrust
  - research
---

# Native calls from interpreted rust-analyzer code

The [MIR runner](../MIR_RUN.md#native-dependencies) can now resume an interpreted caller after a typed call into a dependency. Two experiments separate the caller and callee cases. Both use rust-analyzer [`ab4c80c`](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea). Neither runs the server or the entire analysis command.

## What ran

1. Cargo checks the unchanged [`stdx::char_has_case`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197). Its MIR calls lowercase first and branches on the result. The VM asks the native adapter for uppercase only when the first result is false. Both methods come from the pinned sysroot and may inline inside the adapter.
2. A [four-line test caller](../../tests/mir/keep.rs) uses the scalar condition from [analysis-stats](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/rust-analyzer/src/cli/analysis_stats.rs#L595-L597). Its MIR calls the real [`parser::is_rust_whitespace`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) in the Cargo archive and negates the returned boolean. The [binding check](../../src/mir/native.zig) requires a reference in the adapter object and a definition of that exact symbol in the archive. The surrounding iterator, allocation and string collection stay outside this test.

The [harness](../../scripts/bench_mir_native.py) runs the [stock oracle](../../tests/mir/whitespace.rs) and VM over all 1,112,064 Unicode scalar values in ascending order. It compares every output byte and requires successful exit, an ordered trace, only the root in MIR, no root archive on the VM path and no backend audit record for the root. On U+0000 each dependency returns false. The parser caller negates that result to true. Local promotion is disabled for measurement. Each VM run reports zero ZJIT returns. [Separate tests](../../scripts/test_mir.py) exercise a promoted local leaf alongside a native dependency, edits, ABI refusals, a changed compiler input and an inline-only dependency.

| Interpreted caller | True results | Completed dependency calls per VM sweep |
| --- | ---: | --- |
| `stdx::char_has_case` | 4,766 | 1,112,064 lowercase + 1,109,324 uppercase = 2,221,388 |
| `t63_probe::keep` | 1,112,053 | 1,112,064 calls to the Cargo parser |

A separate stock pass counted 2,740 lowercase inputs. That exactly accounts for the skipped uppercase calls. The 11 false results for the second caller match the [direct parser sweep](mir-parser.md). All 64 launches agreed with the corresponding stock table. The [raw rows](mir-native/raw.csv) include SHA-256 digests for both tables.

## Timings

[Measured revision](https://github.com/pyrlyn/zrust/commit/bb3bf1dd67f477d106c641a1f0b3be0d4a2ce110) on an Apple M3 Max, macOS 27.0.1, Zig 0.17.1 and Rust nightly-2026-11-24. See the [host, flags and binary identities](mir-native/host.json) and [summaries](mir-native/summary.csv). The [ZJIT pin](../../build.zig.zon) is unchanged.

The harness waited up to three seconds before each pair for a one-second sample with at least 75% CPU idle. It ran on timeout and retained every pair. Idle ranged from 0.00% to 81.80% before the pairs and 0.06% to 72.26% during them, including benchmark activity. Only 2 of 32 pairs met both idle thresholds from the [single-file experiment](mir-run.md). The CSV field `accepted` records correctness. Treat these as observations on a shared host.

Each time is in milliseconds, median [minimum–maximum] over eight runs per cell. The first result is the parent's observation of the first completed predicate on stderr. Completion includes writing the table and exiting. Validation follows exit.

| Stage | stdx stock | stdx MIR | Parser caller stock | Parser caller MIR |
| --- | ---: | ---: | ---: | ---: |
| Cold, dependency window | 745.0 [740.0–2,030.0] | 750.0 [720.0–1,450.0] | 1,230.0 [1,170.0–2,730.0] | 1,335.0 [1,190.0–2,540.0] |
| Cold, first result | 1,667.5 [1,651.3–3,797.4] | 1,528.2 [1,485.8–3,369.4] | 1,853.0 [1,782.3–3,760.6] | 1,983.3 [1,793.2–3,970.8] |
| Cold, complete sweep | 1,686.4 [1,670.5–3,825.8] | 1,584.3 [1,541.5–3,470.5] | 1,868.6 [1,797.4–3,781.3] | 2,028.1 [1,837.6–4,046.5] |
| Prepared, first result | 855.2 [827.6–1,281.1] | 663.0 [646.2–860.2] | 588.4 [551.0–997.7] | 587.5 [522.5–931.2] |
| Prepared, complete sweep | 874.7 [846.8–1,305.5] | 719.6 [702.5–938.9] | 603.8 [566.2–1,018.6] | 631.8 [566.3–1,012.6] |

With prepared dependencies, MIR delivered the first stdx result earlier in all eight pairs. The median paired change was −198.7 ms. The parser caller was split four to four, with almost identical first-result medians. Cold parser runs favored stock in five of eight pairs. The dependency window alone reached a median of 1,335 ms for cold parser calls from MIR.

## Cost of binding a dependency

| Stage | stdx | Parser caller |
| --- | ---: | ---: |
| Cold, native binding | 355.2 [335.9–459.7] | 357.2 [338.8–888.7] |
| Prepared, VM through Cargo exit and decoding of envelope | 308.5 [290.6–432.8] | 193.2 [171.2–377.3] |
| Prepared, root frontend in Cargo | 190.0 [180.0–260.0] | 50.0 [40.0–100.0] |
| Prepared, root backend section in Cargo | 10.0 [10.0–20.0] | 10.0 [0.0–10.0] |
| Prepared, export MIR | 3.873 [3.477–5.161] | 3.547 [3.369–8.788] |
| Prepared, decode and validate MIR | 0.047 [0.045–0.057] | 0.046 [0.043–0.089] |
| Prepared, native binding | 353.8 [335.2–421.2] | 379.5 [335.7–546.6] |
| Prepared, rest of sweep after first result | 56.2 [55.7–78.2] | 43.7 [42.5–80.5] |
| Prepared, compile and link stock oracle | 193.6 [171.4–273.0] | 190.5 [172.1–388.6] |
| Prepared, launch and run linked oracle | 101.9 [94.0–127.4] | 98.1 [92.9–107.2] |
| Prepared, runner peak (MiB) | 4.0 [4.0–4.0] | 4.3 [4.3–4.4] |
| Prepared, child peak (MiB) | 166.6 [166.2–166.8] | 90.8 [89.8–91.1] |

In the prepared runs, the median fraction of time to first result spent in binding was 52.0% for stdx and 64.8% for the parser caller, computed per launch. Each prepared adapter took longer to build and load than the entire remaining sweep. Reusing a verified adapter would target the largest measured preparation cost. Such reuse would need to invalidate on changes to the toolchain, target, adapter, flags and linked dependencies. This experiment builds a fresh image every time.

## Timing boundaries

- The [shared harness](../../scripts/bench_mir_parser.py) alternates case and mode order by round. Each cold pair uses two empty Cargo targets. Toolchains, the runner, shim and registry sources are prepared. The OS file cache is shared. The prepared pair reuses each mode's own target, touches the root in a private Git archive without changing source bytes and requires exactly one rebuilt Cargo unit. Incremental compilation is off.
- Adding the probe happens once outside the timer. An offline Cargo graph check requires the probe to be the sole lockfile change. Timed builds use `--locked --offline`. The source checkout is never edited.
- The dependency window in Cargo timings runs from the earliest dependency start through the latest dependency finish. Work can overlap the root, so the columns are not additive. Cargo reports coarse frontend and backend sections. On the MIR path the backend section includes export.
- Stock builds the selected root, then compiles and links the measurement executable on every run. `launch_ns` measures just launching that executable and completing the sweep. The VM times include Cargo, the dump-only root, preparation and a fresh native adapter. Both paths use the same root flags. The measurements describe these two launch workflows. They cannot isolate compiler speed or predict editor latency.
- `frontend_done_ns` runs through Cargo exit and envelope decoding. `export_ns` is nested compiler work through serialization. `decode_ns` covers VM preparation. `bind_ns` includes matching Cargo records, snapshotting and checking the selected file where applicable, compiling and linking the adapter, verifying symbols for the parser, loading the image and resolving the entries. The prepared path pays this cost again.
- `remaining_ns` runs from the first VM result through the table write. It includes control flow, validation and output. It cannot be interpreted as the cost of a single ABI crossing. `runner_rss` and `children_rss` are separate Darwin peak resident sizes in bytes from `getrusage`. They do not measure a simultaneous process-tree peak.

## Reproduce

Set `RA` to the absolute path of the clean [pinned checkout](../MIR_RUN.md#cargo-library-mode) and prepare its Cargo downloads. Use a fresh output directory.

```sh
mise install
mise run test-mir
mise run test-mir-native -- --source "$RA"
mise run bench-mir-native -- --source "$RA" --rounds 8 --idle-wait 3 --out target/native-measurement
```

The test runs one cold pair per case. The benchmark writes `raw.csv`, `summary.csv` and `host.json`. Omit `--native` in normal library runs to retain the existing refusal of external calls.
