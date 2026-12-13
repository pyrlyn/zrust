# T38. Stream incremental identity inputs

Measured on 2026-12-13, macOS arm64. A is b3d9c5f514483949b7641cb476b80c015c2893c7
(`zrust` in raw.jsonl). B is ab4a415245d6d82ae197c74d894f805bf9808999 (`base`, the external
installation argument). Only the release shim was replaced. See host.json for hashes, compiler and linker.

For every incremental crate the shim reads 5,897,272 bytes across three images. The largest
allocation for this step was 2,992,288 bytes. The new scratch buffer is 65,536 bytes. It still
reads every byte. No timestamp shortcuts, profile changes or cache relocation.

| Debug workload | A median ms [min, max] | B median ms [min, max] | A / B max RSS median MiB |
|---|---:|---:|---:|
| CLI clean | 411 [350,433] | 471 [390,978] | 109.9 / 108.7 |
| CLI body | 170 [158,234] | 224 [190,243] | 102.4 / 101.2 |
| Workspace clean | 1005 [980,1151] | 985 [891,1011] | 110.4 / 109.2 |
| Workspace body | 211 [170,239] | 185 [166,225] | 103.2 / 101.6 |
| Workspace input | 207 [200,369] | 190 [183,226] | 108.0 / 107.3 |

Five alternating rounds, all programs checked against the same output oracle. Both arms passed
the panic/drop test, source breakpoint resolution and profile switch. Disk and binary size did
not improve. A sub-millisecond isolated saving does not explain tens of milliseconds end to end.

### Review re-measurement: the CLI regression does not reproduce

Same isolation (A = baseline b3d9c5f installation, B = the same with only this shim), the T37
harness at 2140e1e (no disk sampling during timed builds), 20 alternating rounds per arm,
`--cases cli workspace --profiles debug`, every build's output verified. The host was busy
(load average about 10). Raw rows: review-raw.jsonl, host: review-host.json. Paired by round,
median of B/A − 1 with a 95% bootstrap interval:

| Step | CLI | Workspace |
|---|---:|---:|
| clean | −1.9% [−5.1, +6.1] | +0.2% [−10.9, +1.9] |
| body | +1.0% [−3.6, +8.4] | −2.0% [−5.7, +12.5] |
| revert | −2.8% [−10.5, +3.5] | −0.8% [−5.3, +6.0] |
| feature | +1.9% [−6.7, +8.1] | −0.4% [−5.4, +5.5] |
| input | | +0.4% [−3.8, +3.9] |

CLI body medians were 226.4 ms (A) and 229.2 ms (B); p95 268.3 and 338.8. No step shows a
difference distinguishable from noise, so the earlier 170 → 224 ms was noise on five rounds.
Peak RSS of the build is 1.1–1.4 MiB lower with B in every building step, as the removed
whole-image buffers predict. No wall-clock speedup is claimed.

In digest.csv 0 is whole-file and 1 is streaming. Over 18 alternating pairs the medians were
2.369 and 2.013 ms (ranges 1.849–4.673 and 1.910–2.956). alternatives.csv is an earlier screen
with 0 whole-file, 1 rustc SourceFileHash Blake3 and 2 SHA256 (2.428, 3.795 and 13.858 ms).
These were warm files on a shared host. Treat the isolated numbers as diagnostic.

## Reproduction

Build the baseline and candidate with `mise install` and `mise run build -- -j1`. To isolate the
shim, copy the baseline zig-out to a new directory and replace only lib/libzrust_shim.dylib with
the candidate's. In the T37 harness checkout 0ee5af53a7c168678a1d4cd807707eb6807d7d99 use the
baseline zig-out and run the first command. Run the second in the T38 checkout including the probe.

```sh
mise run bench-cargo -- --out "$RESULTS" --base "$CANDIDATE" --tools zrust base --profiles debug --check
ZR_BENCH_DIR="$BASELINE" mise run bench-shim-identity
```

The shim unit suite passed 18 tests including the new whole-slice equivalence and length checks.
Each raw row uses bytes and milliseconds. RSS is wait4 high water, not summed simultaneous RSS.
A replay_possible audit includes stderr from fresh dependencies. Use clean builds for attribution.
