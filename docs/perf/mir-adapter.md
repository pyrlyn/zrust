---
title: Reusing checked native adapters from MIR
tags:
  - zrust
  - research
---

# Reusing checked native adapters from MIR

With prepared dependencies and an unchanged parser, the median time to the first answer fell from 531.3 ms with a fresh adapter to 364.6 ms with reuse. After a real parser edit the cache missed and the median increased from 805.8 ms to 878.2 ms. The following launch reused the updated entry. The measurements show a benefit for repeated launches on this host, with an extra cost on the edit path.

The [opt-in cache](../MIR_RUN.md#reusing-a-native-adapter) stores the verified adapter object and dynamic library. Each launch still checks the root with Cargo and rustc, validates the MIR and ABI, loads a private image and executes the entire sweep. Reuse applies only to native dependencies. Local ZJIT promotion is disabled in these runs.

## Correctness

The [harness](../../scripts/bench_mir_adapter.py) exercised two paths in rust-analyzer [`ab4c80c`](https://github.com/rust-lang/rust-analyzer/tree/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea).

- The original [`stdx::char_has_case`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/stdx/src/lib.rs#L195-L197) stayed in MIR. Each sweep completed 1,112,064 lowercase calls and 1,109,324 uppercase calls through the native sysroot adapter. Exactly 4,766 scalars returned true.
- A [test caller](../../tests/mir/keep.rs) in MIR negated the result of the real Cargo-built [`parser::is_rust_whitespace`](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/lib.rs#L59-L64). Each sweep completed 1,112,064 calls to the parser. A deliberate test edit added U+00A0 to the [private predicate](https://github.com/rust-lang/rust-analyzer/blob/ab4c80c6aaef780c7f046b53bf5ecb54be4715ea/crates/parser/src/frontmatter.rs#L267-L295) in the harness's temporary checkout. Only the byte for U+00A0 changed, reducing the number of true caller results from 1,112,053 to 1,112,052. The original checkout stayed clean.

All 162 launches matched the corresponding [stock Rust oracle](../../tests/mir/whitespace.rs) byte for byte over 1,112,064 valid `char` inputs. Baseline table digests matched the [original native sweeps](mir-native/raw.csv). The [raw rows](mir-adapter/raw.csv) also record the edited table's SHA-256, `d7e77e324ad62d5c0fbc6e2e67ed204f88d0cf6c3c24c103de43864d9b7add31`.

| State | Expected cache behavior | Runs with cache enabled |
| --- | --- | ---: |
| Cold, both callers | Build and publish into an empty directory | 18 |
| Prepared, both callers | Hit, no compiler invocation for the adapter | 18 |
| Dependency edit, parser caller | Rebuild parser and caller, publish a second entry | 9 |
| After edit, parser caller | Hit the updated adapter and return the updated table | 9 |

Each cached run checked its hit and publication counters, adapter build time and number of files. Each VM run checked the order of first returns, per-slot counters, absence of a native root archive and zero ZJIT returns. The [local suite](../../scripts/test_mir.py) independently counts compiler invocations with a rustc wrapper. It covers a caller-only edit, a same-size direct dependency edit with restored modification time, a transitive edit, a changed wrapper at the same path, signature and native link refusals, a missing archive reference, unsafe directories, symlinks, parallel writers and damaged or swapped entries.

## Launch timings

[Measured revision](https://github.com/pyrlyn/zrust/commit/ba1c4e7a3bbcb50d04bb55ccd28790800934852c) on an Apple M3 Max, macOS 27.0.1, Zig 0.17.1 and Rust nightly-2026-11-24. The [host record](mir-adapter/host.json) includes the pinned source, flags, binary and fixture identities. See the [per-metric summaries](mir-adapter/summary.csv) for all stages and memory peaks.

The harness waited up to three seconds before each triple for one second with at least 75% CPU idle. It ran on timeout and kept all 54 triples. CPU idle ranged from 0.00% to 82.38% before a triple and from 2.80% to 76.07% during one, including the benchmark itself. 2 of 54 triples met both [single-file CPU thresholds](mir-run.md). The `accepted` field records correctness. These shared-host timings have substantial variation.

All tables show milliseconds as median [minimum–maximum] over nine rounds. The parent clock starts before the build command. **First result** ends when the parent observes the first answer for U+0000 on stderr. Only completed, checked sweeps enter the report.

| Case | State | Stock Rust | Fresh adapter | Cache enabled |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 2,226.2 [1,637.6–5,321.0] | 2,040.8 [1,516.3–3,866.3] | 1,968.4 [1,469.0–2,677.2] |
| stdx | Prepared | 1,073.3 [825.9–1,313.9] | 783.2 [641.1–2,024.3] | 650.7 [463.3–960.9] |
| Parser caller | Cold | 2,609.4 [1,837.1–3,195.8] | 2,469.5 [1,774.1–3,144.7] | 2,461.4 [1,877.1–3,798.9] |
| Parser caller | Prepared | 586.9 [506.8–872.7] | 531.3 [501.7–732.2] | 364.6 [337.8–462.3] |
| Parser caller | Dependency edit | 939.5 [813.6–1,513.6] | 805.8 [713.8–1,080.2] | 878.2 [740.2–1,192.5] |
| Parser caller | After edit | 601.5 [524.3–1,011.6] | 523.2 [495.1–3,032.9] | 396.7 [322.2–1,206.8] |

Compared within each round, reuse delivered the prepared answer earlier in all nine rounds for both cases. The median paired saving was 174.3 ms for stdx and 148.6 ms for the parser caller. On the edit itself, seven of nine cache-enabled launches were slower, with a median paired cost of 75.3 ms. The next hit was faster in eight of nine rounds. These paired statistics use the differences within each round, so they can differ from subtracting the displayed medians. The cold runs had empty caches and cannot demonstrate a benefit from reuse.

**Complete sweep** includes writing the entire table and exiting. Reading back and comparing outputs happens outside this interval.

| Case | State | Stock Rust | Fresh adapter | Cache enabled |
| --- | --- | ---: | ---: | ---: |
| stdx | Cold | 2,252.8 [1,656.7–5,348.4] | 2,101.5 [1,572.5–3,934.9] | 2,027.3 [1,525.1–2,755.5] |
| stdx | Prepared | 1,101.9 [846.3–1,334.0] | 842.9 [699.0–2,095.4] | 725.0 [519.2–1,045.1] |
| Parser caller | Cold | 2,627.7 [1,852.4–3,215.2] | 2,514.4 [1,820.2–3,195.8] | 2,515.0 [1,921.2–3,882.8] |
| Parser caller | Prepared | 602.6 [521.3–893.5] | 575.1 [545.6–787.8] | 416.3 [383.0–521.7] |
| Parser caller | Dependency edit | 955.6 [830.0–1,537.6] | 850.1 [758.2–1,143.8] | 924.1 [785.8–1,251.1] |
| Parser caller | After edit | 618.8 [541.5–1,034.9] | 566.8 [539.3–3,088.3] | 440.3 [366.6–1,277.1] |

## What a hit saves

`bind_ns` includes resolving artifacts, checking the selected input, lookup, any adapter build, symbol validation, loading, resolving the entries, any publication and temporary file cleanup. A hit has zero adapter compilation and publication time. It still needs the key, a verified private copy and a fresh library handle.

| Case | State | Fresh binding | Binding with cache |
| --- | --- | ---: | ---: |
| stdx | Cold | 370.0 [341.1–694.5] | 385.0 [339.2–531.4] |
| stdx | Prepared | 350.3 [332.3–1,400.2] | 166.1 [134.8–380.2] |
| Parser caller | Cold | 385.9 [342.4–419.4] | 426.3 [375.1–692.7] |
| Parser caller | Prepared | 346.2 [336.5–420.7] | 185.4 [174.5–229.6] |
| Parser caller | Dependency edit | 372.5 [340.4–587.5] | 404.7 [377.5–544.8] |
| Parser caller | After edit | 341.7 [333.3–1,688.8] | 193.9 [168.3–275.7] |

Prepared parser binding fell from a median of 346.2 ms to 185.4 ms. A median 104.7 ms of the hit path went to key generation, lookup and materialization. On an edit, the cache-enabled run spent 110.3 ms [94.5–182.6] compiling and linking the replacement. The parser entry occupied 18,820 bytes, or 37,640 bytes with both versions retained. The sysroot adapter occupied 443,036 bytes. The following breakdown uses cache-enabled launches except where labeled fresh or stock.

| Stage | stdx | Parser caller |
| --- | ---: | ---: |
| Cold dependency window | 1,040.0 [710.0–1,490.0] | 1,740.0 [1,230.0–2,820.0] |
| Cold lookup | 66.7 [57.5–77.5] | 126.0 [95.6–354.9] |
| Cold compile and link | 112.8 [96.1–257.2] | 123.0 [99.7–153.2] |
| Cold publication | 2.262 [1.579–15.301] | 0.884 [0.698–1.934] |
| Prepared, through Cargo and envelope decoding | 477.6 [305.4–716.4] | 174.1 [158.4–226.3] |
| Prepared, MIR export | 4.965 [3.690–7.182] | 3.617 [3.260–4.503] |
| Prepared, MIR decode and validation | 0.056 [0.047–0.076] | 0.049 [0.043–0.056] |
| Prepared, fresh compile and link | 162.4 [146.7–1,196.0] | 169.5 [158.9–240.8] |
| Prepared, lookup including key and materialization | 78.4 [57.1–99.5] | 104.7 [98.3–142.5] |
| Prepared, remaining VM sweep and write | 62.3 [53.7–143.1] | 44.6 [43.0–58.7] |
| Prepared, launch and run linked stock oracle | 104.7 [93.3–284.7] | 98.2 [91.5–113.8] |

These intervals overlap. Export is nested in the frontend interval. Cargo can compile independent units concurrently and start the root before all dependencies finish. The dependency window uses the first dependency start and the last dependency finish in Cargo's coarse timing report.

## Method and limits

- The [shared driver](../../scripts/bench_mir_parser.py) rotates stock, fresh and cached mode order each round and alternates the two cases. Each mode gets a separate empty Cargo target per case and round. Only the cache-enabled mode gets an adapter directory. The installed toolchains, runner, shim and downloaded registry sources are ready. OS file caches remain shared.
- The [workspace setup](../../scripts/bench_mir_native.py) verifies the pin and checks that the test caller is the only lockfile change. Cargo builds run offline and locked with incremental compilation off. The harness touches the caller in the temporary checkout and checks Cargo unit counts. Only the caller is rebuilt in prepared and after-edit runs. The edit must rebuild exactly the parser and caller. Output and timing checks use the same thresholds and data in every round.
- Stock builds and links a separate measurement executable on every launch. The linked stock row starts after that work. The fresh mode uses the [T63 workflow](mir-native.md). Cache-enabled launches also opt into Cargo content fingerprints, identify the toolchain and freeze the Cargo library search set. End-to-end differences include these costs. They do not predict server startup, editor latency or the cost of an isolated native call.
- `cache_lookup_ns` includes key generation, verification and materialization. `adapter_build_ns` covers rustc and linking. `cache_store_ns` covers writing and publishing the verified pair. `remaining_ns` measures the VM after the first result through the output write. `cache_bytes` counts the combined size of all entries in the private directory. `runner_rss` and `children_rss` report separate Darwin process peaks in bytes.

## Reproduce

Follow the [checkout instructions](../MIR_RUN.md#cargo-library-mode) and set `RA` to the clean pinned checkout. Use a new output directory.

```sh
mise install
mise run test-mir
mise run test-mir-adapter -- --source "$RA"
mise run bench-mir-adapter -- --source "$RA" --rounds 9 --idle-wait 3 --out target/adapter-measurement
```

The short command runs one complete 18-launch differential. The longer command writes `host.json`, `raw.csv` and `summary.csv`. The [storage contract](../MIR_RUN.md#storage-and-trust) describes invalidation and trust limits. Omit `--adapter-cache` to disable reuse.
