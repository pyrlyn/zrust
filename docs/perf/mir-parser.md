---
title: Running a rust-analyzer predicate through Cargo, MIR and ZJIT
tags:
  - zrust
  - research
---

# Running a rust-analyzer predicate through Cargo, MIR and ZJIT

The [public parser function](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64) calls [a local whitespace predicate](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295). The [analysis-stats command](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/rust-analyzer/src/cli/analysis_stats.rs#L595-L597) uses that API. This measures the two-function call graph in the original crate. Server startup, parsing an entire file and LSP latency remain separate questions.

## Correctness

All 54 invocations agreed on all 1,112,064 Unicode scalar values. Exactly 11 answers were true, including U+200E and excluding U+00A0. The full output SHA-256 was `87813cccbea473dc1282965e86f2832df6e4880818be724764aa743a299f3e45`. Each invocation used one VM or one stock process. The [runner](../MIR_RUN.md#cargo-library-mode) kept the public wrapper interpreted. Entry 32 of the private leaf finished interpreted. Its first native return was entry 33 with argument 32 (U+0020) and result 1. The tiered runs recorded 1,112,032 completed native calls each. Interpreter-only runs recorded zero.

The [harness](../../scripts/bench_mir_parser.py) checks the complete tables byte for byte outside the timer. It also requires two exported functions, an actual return from a different function than the root, monotonic events, no backend audit records for the runner and no parser archive in its target directory. The [local tests](../../scripts/test_mir.py) additionally cover a root that is itself a leaf, both sides of the surrogate interval, a high threshold, repeated launches, a source edit, unsupported reachable code and whole-crate borrow checking.

## Measurements

[Implementation and harness](https://github.com/pyrlyn/zrust/commit/262c984e48b24e5bde76a733791fdf143d37aa49) on Apple M3 Max, macOS 27.0.1, Zig 0.17.1 and nightly-2026-11-24. See [host and binary identities](mir-parser/host.json), [all runs in execution order](mir-parser/raw.csv) and [per-metric summaries](mir-parser/summary.csv).

The machine was shared. The harness waited up to three seconds per triple for a one-second sample with at least 75% idle CPU. It ran on timeout and retained every measured triple. Pre-run idle ranged from 5.38% to 78.5%. Idle during each triple, including the benchmark's own CPU use, ranged from 15.21% to 59.14%. The CSV field `accepted` records correctness. These observations do not meet the [single-file experiment's CPU admission rule](mir-run.md). Treat them as local workflow timings.

Each cell shows milliseconds as median [minimum–maximum] over nine trials per mode and starting state. Times overlap. For example, export is part of the command that produces the first answer.

| Stage | Stock Rust | MIR | MIR + ZJIT |
| --- | ---: | ---: | ---: |
| Cold, dependency window | 1070.0 [970.0–2200.0] | 1070.0 [1000.0–3540.0] | 1120.0 [1020.0–6910.0] |
| Cold, first answer | 1978.5 [1859.4–4476.7] | 1503.7 [1417.2–5858.2] | 1543.7 [1440.2–9605.7] |
| Cold, complete sweep | 1995.4 [1874.1–4491.3] | 1578.1 [1490.9–5934.2] | 1581.7 [1479.0–9646.0] |
| Prepared, first answer | 904.5 [836.6–4853.3] | 362.0 [344.8–3274.4] | 371.8 [351.2–2251.8] |
| Prepared, complete sweep | 919.0 [851.7–4870.5] | 437.6 [419.7–3349.1] | 411.1 [390.6–2297.8] |
| Prepared, parser frontend | 220.0 [200.0–300.0] | 220.0 [210.0–1490.0] | 220.0 [210.0–620.0] |
| Prepared, parser backend section | 140.0 [140.0–170.0] | 10.0 [0.0–10.0] | 10.0 [0.0–20.0] |
| Prepared, compile and link oracle | 191.7 [180.8–3706.8] | — | — |
| Prepared, launch and run linked oracle | 101.2 [83.9–167.8] | — | — |
| Prepared, export MIR | — | 0.190 [0.171–0.225] | 0.208 [0.171–0.278] |
| Prepared, decode and validate | — | 0.062 [0.052–0.080] | 0.053 [0.050–0.107] |
| Prepared, compile leaf | — | — | 0.082 [0.080–0.188] |
| Prepared, full switching pause | — | — | 0.088 [0.086–0.194] |
| Prepared, remaining sweep after threshold | — | 74.5 [73.1–84.0] | 38.7 [37.9–45.4] |

The first answer arrives before promotion. With prepared dependencies its median was 362.0 ms interpreted and 371.8 ms with promotion enabled. After entry 32 the remaining sweep took 74.5 ms interpreted and 38.7 ms with the native leaf, including the output write. The median full pause of 0.088 ms gives little reason to introduce background compilation here.

Cold total medians were 1,578.1 ms interpreted and 1,581.7 ms tiered. These runs show no reliable improvement in cold time from promotion. Dependency preparation occupies much of the cold run. The stock workflow also pays for the parser's native code and a separate oracle build and launch. Only the separate stock launch row starts after linking. These totals cannot isolate a compiler speedup or predict an editor's response time.

## Timing boundaries

- Each cold group starts with three empty target directories. The Cargo registry, toolchains, ZRust runner and shim are already installed. The OS file cache stays warm. The prepared group reuses each mode's own dependencies. The harness touches the parser source in a private archive without changing its bytes and requires Cargo to rerun only the parser unit. Incremental compilation is off.
- The dependency window spans the first dependency start through the last dependency finish in Cargo's timing report. Units can run concurrently and overlap parser compilation. Cargo section timestamps have coarse resolution. The Cargo codegen section of a dump-only build can include the shim's export work.
- Stock builds the parser through Cargo, finds the artifacts in Cargo JSON and builds and links a separate [Rust oracle](../../tests/mir/whitespace.rs). It traverses the Rust `char` range. The runner invokes Cargo through rustup, decodes the selected graph and traverses scalar values in Zig. Both use the same parser codegen flags. The baseline includes oracle compilation and linking on every trial. A ready executable has a different cost.
- The parent times from process launch to observing the first answer on stderr and to process exit after the entire stdout table is written to a temporary file. Checkout, waiting, comparison and timing-report parsing are outside those measurements. The two first-answer markers describe U+0000. The harness validates the table after exit.
- `frontend_done_ns` measures time inside the runner through Cargo exit and envelope decoding. `export_ns` spans mono-item collection, graph selection and binary serialization before the hex transport. `decode_ns` includes ZRMIR decoding and VM preparation. `jit_ns` measures the single synchronous attempt. `pause_ns` extends through scratch disposal. `steady_ns` starts at the same call threshold in both VM modes and includes the remaining calls and final table write.

## Reproduce

Follow the [checkout and toolchain instructions](../MIR_RUN.md#cargo-library-mode). Set `RA` to the clean checkout at `ab4c80c6aaef780c7f046b53bf5ecb54be4715ea`. The [archive reader](../../scripts/cargo_external.py) verifies the pin and reads the Git tree. The output directory must be new.

```sh
mise run test-mir
mise run test-mir-parser -- --source "$RA"
mise run bench-mir-parser -- --source "$RA" --rounds 9 --idle-wait 3 --out target/parser-measurement
```

`--out` names a new directory under an existing parent only you can write to; `..`, an existing directory and a
parent others can write to are refused, as in `bench-cargo`.

`test-mir-parser` runs a single cold differential. The longer command rotates the three modes and records a cold triple followed by its prepared triple in each round. All Cargo builds are locked and offline.
