---
title: "T37. Cargo baseline on Apple Silicon, 2026-12-13"
tags:
  - zrust
  - research
---

# T37. Cargo baseline on Apple Silicon, 2026-12-13

No overall advantage established. The two backends have no common prebuilt frontend here.
Compare each with its own LLVM control. Cross-table observations are diagnostic only.

A later same-host run on Linux x86-64 against Forge v0.2.4 is [T73](t73/results.md).
The rust-analyzer cold-start suite against v0.2.4 on Apple Silicon is [T74](t74/results.md).

## Reproduce

The [release list](https://github.com/0xtlt/forge/releases) identified
[Forge v0.2.0](https://github.com/0xtlt/forge/releases/tag/v0.2.0) as Latest on the run date.
The verified arm64 manifest identifies [3d67651fed3d7c99d6664f549d66b2c7a3504063](https://github.com/0xtlt/forge/tree/3d67651fed3d7c99d6664f549d66b2c7a3504063).
ZRust binaries were built from b3d9c5f514483949b7641cb476b80c015c2893c7 with Zig 0.17.1
safe and LLVM 22.1.8. The harness evolved from the initial working tree (baseline, trace)
through 0ee5af53a7c168678a1d4cd807707eb6807d7d99 (Tokio and cross)
to eeb89088247a0816525d3653e29e97798e4e4826 (additional functional checks).
No compiler sources changed in T37. [Host record](t37/baseline-host.json) includes artifact hashes.

Use an absent result directory under an existing parent only you can write to, outside the system temporary directory, so the raw rows are kept. Only pass a trusted local build of your own to --base. Forge executable and backend checksums are pinned for macOS arm64. The example assumes rustup 1.100.1 and the pinned nightly are
installed, and starts in the T37 checkout. Leave room for temporary builds. Large is opt-in.

```sh
mise install
RUSTC_WRAPPER= mise run build -- -j1
mise run test-bench-cargo
out=$HOME/zrust-bench/$(date +%Y%m%d-%H%M%S); mkdir -p -m 700 "$out"
curl -fLsS https://github.com/0xtlt/forge/releases/download/v0.2.0/forge-v0.2.0-aarch64-apple-darwin.tar.gz -o "$out/forge.tgz"
echo "fbf9df2e8b109f3241b2130adabb8c2313338194b38fccd4c4a3cb4fab2fefa0  $out/forge.tgz" | shasum -a 256 -c - && tar -xzf "$out/forge.tgz" -C "$out"
mise run bench-cargo -- --out "$out/baseline" --tools nightly zrust forge stable --forge "$out" --check
mise run bench-cargo -- --out "$out/tokio" --tools nightly zrust forge stable --forge "$out" --cases tokio --check
mise run bench-cargo -- --out "$out/cross" --tools zrust forge --forge "$out" --profiles debug --cases cli --cross
mise run bench-cargo -- --out "$out/trace" --runs 1 --cases cli --profiles debug --trace
mise run build -- -Doptimize=debug -j1 --prefix "$out/debugtools"
```

A failed exact-line check makes --check exit nonzero after writing the measurements.
The initial baseline lacked that check. Its [separate rerun](t37/functional.jsonl) used one round.
The [trace](t37/fulltrace.jsonl) is a separate single diagnostic with -Ztime-passes, in seconds.
Ignore stale timings on fresh crates. For the body edit, ZRust spent 25 ms in codegen_crate
and 52 ms in run_linker, nightly LLVM 11 and 54. Nested link phases overlap. Reuse was 20/21
regular ZRust units. A preliminary short RUSTUP_TOOLCHAIN disabled Cargo's compiler metadata
cache. The measured runs use the full installed toolchain directory name.

### An external workspace: rust-analyzer

`--cases rust-analyzer` builds the `rust-analyzer` binary of
[rust-analyzer](https://github.com/rust-lang/rust-analyzer) at its release tag
[2026-12-07](https://github.com/rust-lang/rust-analyzer/releases/tag/2026-12-07), commit
ab4c80c6aaef780c7f046b53bf5ecb54be4715ea, from a clean checkout named by `--project-src`
(any other commit or a local change is refused). Each trial copies it without `.git`, fetches its
locked dependencies untimed into one registry under the result directory, then times: a clean
build, a no-op, `--edits` leaf body edits (default 20) in `crates/rust-analyzer/src/version.rs`,
each with a marker of its own that `rust-analyzer --version` must print, and one public API edit
(a new `pub fn` in `ide-ssr`, which `ide` and `rust-analyzer` depend on). The project's own
profiles are kept: its dev profile has `debug = 1`. `--jobs` sets `cargo -j` (default 2, as for
the fixtures); `--cross` adds a build from a second copy into an empty target with the shared
object store. Each trial refuses to start below 20 GiB free unless `--min-free-gib` says otherwise.

```sh
git clone --depth 1 --branch 2026-12-07 https://github.com/rust-lang/rust-analyzer.git "$out/rust-analyzer"
mise run bench-cargo -- --out "$out/ra" --tools nightly zrust forge stable --forge "$out" \
    --cases rust-analyzer --project-src "$out/rust-analyzer" --profiles debug --jobs 16 --runs 5 --check
```

## Measurements

[Raw CLI and workspace](t37/baseline.jsonl), [Tokio](t37/tokio.jsonl), [cache](t37/cross.jsonl)
and [all medians, minima and maxima](t37/summary.csv). Columns below give milliseconds for clean,
no change and body edit, then bytes for the linked program, a stripped copy and allocated files
after returning from the extra feature. Every timing cell below has five observations.

### Nightly control and ZRust

rustc 20fe935d50367c0ff8872c2ebfa050c5c99d9201, Cargo ae8f06eb41b8c4a534d0f280f1b9d287f45ead73,
1.102.0-nightly, stock LLVM 23.1.6. Auto chose native for all 22, 62 and 58 clean debug units
respectively. Release required LLVM for 2/2, 2/6 and 12/12. ZRust also supports explicit llvm
and strict zjit. See [provider rules](../ZJIT.md). No strict release result claimed.

| Case | Profile | Tool | Clean | No-op | Body | Linked | Strip | Final |
|---|---|---|---:|---:|---:|---:|---:|---:|
| cli | debug | nightly | 348.5 | 19.8 | 149.1 | 510296 | 360744 | 2666496 |
| cli | debug | zrust | 396.7 | 20.6 | 179.7 | 487784 | 336152 | 2740224 |
| cli | release | nightly | 377.7 | 20.1 | 164.7 | 455888 | 360568 | 1437696 |
| cli | release | zrust | 390.1 | 25.6 | 177.0 | 431424 | 336056 | 1363968 |
| workspace | debug | nightly | 884.8 | 20.1 | 139.5 | 510280 | 360744 | 5115904 |
| workspace | debug | zrust | 948.4 | 21.3 | 187.0 | 488040 | 336168 | 5439488 |
| workspace | release | nightly | 849.9 | 24.1 | 178.5 | 455888 | 360568 | 2912256 |
| workspace | release | zrust | 1047.9 | 20.6 | 189.3 | 431424 | 336056 | 2797568 |
| tokio | debug | nightly | 997.1 | 29.4 | 233.7 | 1133272 | 677576 | 12554240 |
| tokio | debug | zrust | 1076.0 | 34.5 | 246.0 | 1188072 | 669688 | 12414976 |
| tokio | release | nightly | 1434.7 | 32.7 | 254.8 | 589312 | 449880 | 4096000 |
| tokio | release | zrust | 1495.6 | 27.9 | 293.3 | 566096 | 419816 | 3989504 |

### Stable control and Forge, diagnostic relative to nightly

rustc 20ddd01716a87c0fcf06ae4752d85a4abc15bcdf, Cargo 3acc79c0c841844675bc53a605922dbfc441e750,
1.100.1, stock LLVM 23.1.5. The other bundled plugins target 1.99.1 and nightly-2026-11-13.
[Forge's pinned README](https://github.com/0xtlt/forge/blob/v0.2.0/README.md) describes per-crate LLVM
fallback, host tools and explicit --llvm. We used the wrapper with --no-store. Absence of warnings
is insufficient to certify native execution, especially for the build script and macro.

| Case | Profile | Tool | Clean | No-op | Body | Linked | Strip | Final |
|---|---|---|---:|---:|---:|---:|---:|---:|
| cli | debug | forge | 256.5 | 33.4 | 183.3 | 478488 | 336200 | 2654208 |
| cli | debug | stable | 346.6 | 19.9 | 150.4 | 508440 | 360248 | 2883584 |
| cli | release | forge | 238.9 | 26.5 | 154.2 | 422544 | 336136 | 1380352 |
| cli | release | stable | 333.1 | 17.0 | 145.3 | 490840 | 360056 | 1536000 |
| workspace | debug | forge | 763.9 | 33.9 | 185.0 | 478504 | 336200 | 5165056 |
| workspace | debug | stable | 866.1 | 20.0 | 138.9 | 508456 | 360248 | 5468160 |
| workspace | release | forge | 693.1 | 30.4 | 156.9 | 422544 | 336136 | 2789376 |
| workspace | release | stable | 826.4 | 18.2 | 146.4 | 490840 | 360056 | 3121152 |
| tokio | debug | forge | 1038.2 | 37.9 | 261.6 | 926888 | 487080 | 13021184 |
| tokio | debug | stable | 1387.8 | 33.4 | 210.7 | 1161576 | 709320 | 20037632 |
| tokio | release | forge | 994.9 | 40.9 | 230.0 | 489040 | 386600 | 6524928 |
| tokio | release | stable | 1502.1 | 36.4 | 247.1 | 630776 | 449432 | 7069696 |

### What the results cover

- macOS 27.0.1, aarch64-apple-darwin, Apple ld 27106.1 via default linker, SDKROOT from xcrun.
  Cargo defaults for dev and release, two jobs, unchanged unwind and debug settings.
  ZRUST_INCREMENTAL=always honors Cargo's dev request even on small crates. No release
  incremental override. The compiler currently emits line tables without variable/type parity.
- [Generated sources](../../scripts/cargo_fixture.py) use a std CLI, a local proc macro and build
  input, or Tokio 1.48.0 with rt and pin-project-lite 0.2.19 ([lock](../../scripts/tokio.lock)).
  No registry dependencies for the first two. Downloads and lock preparation precede frozen
  builds. Each sequence uses its own HOME, Cargo home and empty target. No external wrappers.
  Rotate the first tool each round. Verify stdout after each build, including revert, input,
  feature and consumer. Tests with catch_unwind and Drop and a profile switch ran once per arm.
- ZRust and stable LLVM matched the requested source line on all three fixtures. On CLI,
  LLDB showed main.rs:3 for ZRust, main.rs:4 for Forge and an inlined uint_macros.rs:3
  for nightly LLVM. This checks offline line mapping only. It does not establish stepping parity.
- runtime_ms includes program launch and the million-iteration workload. The host was shared
  with other work, including small compiler builds. Runtime and wall times are noisy. CLI dev
  --version medians were 12.0 ms (nightly), 12.2 (Cargo with ZRust), 51.7 (Forge) and 12.0
  (stable). This proxy is separate from the no-op and is never subtracted.
- Bytes are logical lengths and st_blocks times 512 per device/inode. target is a subset
  of total, which includes the private HOME, TMPDIR and external stores. Registry inputs and
  harness logs are excluded. APFS clones may share physical extents beyond inode deduplication.
  Peaks sample allocated files every 25 ms plus endpoints and may miss short spikes. Since the
  review of T37 the sampler runs only with --peak, whose rows are for disk and not for time:
  walking the target competes with the build being timed. The rows above predate that change.
  host.json records each tool's frontend and direct_ranking, false when they differ. Each trial
  refuses to start below 6 GiB free (12 for large) unless --min-free-gib says otherwise. RSS is
  wait4 high water, not aggregate concurrent memory. No claim of physical block savings.
- Cross uses two byte-identical source copies with different absolute paths, independent
  targets and one private store per pair. These were not linked Git worktrees. Second CLI
  builds were 274.5 ms for ZRust (zero object hits) and 88.5 ms for Forge, diagnostic only.
  Use audit.totals.cache on clean targets. The shim's file counters miss streamed object
  messages. Ignore provider totals when replay_possible is true. Earlier raw logs retain
  replayed dependency diagnostics, newer runs suppress ambiguous totals.
- The synthetic large case (128 modules) remains unmeasured on this full disk. It is not
  a substitute for a large downstream project. No Linux host was used. Next, repeat on a
  quiet host with space, matched frontends, real worktrees and direct provider instrumentation.

### Tool artifacts only, bytes

| Build | Driver | Code generator | LLVM bridge | shim |
|---|---:|---:|---:|---:|
| ZRust safe | 570856 | 2992288 | 1475336 | 1429648 |
| ZRust debug | 2328088 | 14313840 | 5860376 | 1429648 |
| Forge release | 21495960 | 14960160 | n/a | n/a |
| Forge debug | unavailable | unavailable | n/a | n/a |

[Debug hashes](t37/debug-tools.csv). ZRust always builds its shim in release. The Forge
column is the primary stable plugin. These are individual files, excluding duplicate driver
names, other plugins, shared libraries and installation overhead.
