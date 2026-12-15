# T45: a repeated rust-analyzer edit through the first version check

What one debug edit of rust-analyzer costs until the edited program has run, part by part, and how JIT mode
(`zrust-jit-ld`, T41/T44) changes it. The time counts until `rust-analyzer --version` has printed the version the
edit wrote. This checks freshness and startup. It does not measure LSP readiness or exercise an editor request.

## Setup

- rust-analyzer `ab4c80c` (release tag 2026-12-07), `cargo build -p rust-analyzer --bin rust-analyzer`, Cargo's dev
  profile as the project sets it, `-j16`, offline, `ZRUST_INCREMENTAL=always`.
- ZRust from main `1988133` (T42 merged), default `ZRUST_BACKEND=auto`. Nightly is nightly-2026-11-24 with its own
  LLVM backend, the frontend ZRust runs.
- Body edit: the version string in `crates/rust-analyzer/src/version.rs`, a marker of its own per build. API edit: a
  new `pub fn` in `crates/ide-ssr/src/lib.rs` and a marker of its own in the version string. Every row checked that
  the program printed its build's marker (`version_ok`).
- JIT mode: `RUSTFLAGS="-C prefer-dynamic -C linker=$ZRUST/bin/zrust-jit-ld"` and `--target aarch64-apple-darwin`,
  its own target directory. The executable Cargo leaves is the launcher `zrust-jit-ld` writes.
- Apple M3 Max, 16 cores, 64 GB, macOS 27.0.1. The machine was shared with other builds; load average 6–25 during
  the runs, so p95 columns carry that noise. Avast Antivirus and XProtect are running on it.

## Where a body edit goes

One edit, split with a `RUSTC_WRAPPER` that times each rustc run and adds `-Ztime-passes` to the two
`rust_analyzer` crates (five edits, the figures are the last; the others match to within 0.05 s):

| Part | Seconds |
| --- | ---: |
| Cargo: start, fingerprints of ~250 units, three `rustc -vV`-style probes | ~0.6 |
| rustc, `rust_analyzer` library (where `version.rs` is) | 1.55 |
| — `generate_crate_metadata` | 0.42 |
| — macro expansion | 0.31 |
| — monomorphization collector | 0.22 |
| — `codegen_crate` (ZRMIR and zjit) | 0.14 |
| — partitioning, finishing codegen, dependency graph and result cache | 0.33 |
| rustc, `rust-analyzer` binary | 0.79 |
| — `run_linker` | 0.40 |
| — `codegen_crate` | 0.07 |
| First run of the new executable (214 MB) | 2.7 |
| Second run of the same file | 0.026 |

ZRust's own code generation is about 0.2 s of the edit. The largest single part is the first run.

### The first run

These first launches took longer than repeat launches on this machine.

| File | First run | Second run |
| --- | ---: | ---: |
| `rust-analyzer --version`, 214 MB | 2.0–2.7 s | 27 ms |
| the same bytes copied to a new path | 2.0 s | 27 ms |
| the same with one byte appended and signed again | 1.3 s | 23 ms |
| `hello`, 0.5 MB | 0.22 s | 19 ms |

The timings alone cannot identify the cause. There is no trace attributing the delay to a scanner. JIT mode
uses a launcher and maps the program's objects in memory. It also changes linkage and target flags, so these
runs compare the complete configurations.

## Results

Each p50 is the median and each p95 uses the nearest rank. Totals use the sum of both times in the same row
before computing percentiles. All rows measure repeated edits. The first run is the launch after that edit.

### Body edit, ZRust executable against ZRust JIT, 20 alternating rounds

Seconds, p50 / p95 (`body-aot-jit.tsv`):

| ZRust | Cargo | First run | To the first result |
| --- | ---: | ---: | ---: |
| executable | 2.99 / 3.19 | 2.73 / 4.66 | 5.74 / 7.68 |
| JIT | 2.38 / 2.63 | 0.37 / 0.40 | **2.76 / 3.03** |

### Nightly, ZRust executable and ZRust JIT, body and API edits, 10 alternating rounds

Seconds, p50 / p95, under heavier load than the run above (`nightly-aot-jit.tsv`):

| Edit | Tool | Cargo | First run | To the first result |
| --- | --- | ---: | ---: | ---: |
| body | nightly | 2.83 / 5.45 | 2.82 / 4.12 | 5.68 / 8.25 |
| body | ZRust executable | 3.70 / 5.39 | 2.71 / 2.74 | 6.42 / 8.08 |
| body | ZRust JIT | 3.02 / 4.49 | 0.38 / 1.47 | 3.40 / 5.95 |
| API | nightly | 3.63 / 6.99 | 2.82 / 5.80 | 6.46 / 9.84 |
| API | ZRust executable | 3.58 / 3.84 | 2.70 / 2.79 | 6.30 / 6.56 |
| API | ZRust JIT | 2.95 / 3.17 | 0.37 / 0.48 | 3.35 / 3.56 |

All 100 rows succeeded and printed their own marker.

## To the first LSP answer

The version check shows the build is fresh; it does not show the edited server working. Here the first launch after
each edit starts the new rust-analyzer as a language server on a small Cargo project (`lsp_probe.py`): `initialize`,
`didOpen` of `src/main.rs`, then a hover on a call of a local function, sent once the server reports itself
quiescent and repeated until it answers with that function's signature. The probe turns off the sysroot, build
scripts, proc macros, cache priming and check on save, so the time is the server's start and first analysis, not
the indexing of `std`. `--version` runs after the hover only to check the build is the edit's.

Seconds, p50 / p95 (nearest rank), nightly, ZRust executable and ZRust JIT alternating in each round, load average
3–6. Cargo is the build; the total is Cargo plus the hover answer, all on the same row:

| Edit | Tool | Cargo | `initialize` answered | Hover answered | Edit to the hover |
| --- | --- | ---: | ---: | ---: | ---: |
| body, 20 rounds | nightly | 3.18 / 3.28 | 2.84 / 6.10 | 3.31 / 6.57 | 6.51 / 9.88 |
| body, 20 rounds | ZRust executable | 3.14 / 3.25 | 2.72 / 4.43 | 3.24 / 4.96 | 6.41 / 9.63 |
| body, 20 rounds | ZRust JIT | 2.53 / 2.57 | 0.35 / 0.47 | 0.85 / 0.95 | **3.36 / 3.46** |
| API, 10 rounds | nightly | 3.29 / 3.40 | 2.86 / 5.21 | 3.34 / 5.70 | 6.62 / 9.10 |
| API, 10 rounds | ZRust executable | 3.31 / 3.37 | 2.75 / 3.48 | 3.28 / 4.01 | 6.60 / 7.34 |
| API, 10 rounds | ZRust JIT | 2.68 / 2.75 | 0.35 / 0.37 | 0.85 / 0.87 | **3.51 / 3.58** |

All 90 rows built, answered the hover with the right signature and printed their own marker (`lsp-body.tsv`,
`lsp-api.tsv`). Within the hover column, about 0.5 s is the server's own work after `initialize` in every tool; the
rest is the launch.

### Where JIT mode's Cargo time goes

Three body edits in JIT mode under the timing wrapper (Cargo 2.2–2.4 s after the first):

| Part | Seconds |
| --- | ---: |
| rustc, `rust_analyzer` library | 1.23–1.38 |
| — `generate_crate_metadata` | 0.31 |
| — macro expansion | 0.24 |
| — monomorphization collector | 0.16 |
| — `codegen_crate` (ZRMIR and zjit) | 0.13 |
| — dependency graph and result cache | 0.25 |
| — partitioning, finishing codegen | 0.17 |
| rustc, `rust-analyzer` binary | 0.35–0.41 |
| — `link` (`zrust-jit-ld`: manifest, hard links, launcher) | 0.07–0.10 |
| — `codegen_crate` | 0.07 |
| three probe runs of rustc, every build | 0.12–0.16 |
| the rest of Cargo | ~0.4 |

The probe runs are Cargo's: it kept no `.rustc_info.json` in these target directories and asked nightly the same
three questions on every build. Of the 2.2–2.4 s, the parts ZRust runs (code generation, the JIT "link") are about
0.3 s; the rest is rustc's frontend and incremental bookkeeping, and Cargo.

## Debugging the result

LLDB `lldb-2103.0.34.407` (Xcode), a breakpoint on `version.rs:28`, `run`, a backtrace, then kill; the edited build of each
target directory above:

| Tool | Breakpoint hit, source frames | Session, s |
| --- | --- | ---: |
| nightly executable | yes | 4.3 |
| ZRust executable | yes | 6.9 |
| ZRust JIT (`lldb -- zrust-jit target/.../debug/rust-analyzer`) | yes | 42 |

- rust-analyzer's dev profile sets `debug = 1` (line tables), so no tool shows variables there; the T41/T44 tests
  cover variables with `debuginfo=2`.
- Before this change `zrust-jit target/.../debug/rust-analyzer` failed with `cannot map 0 MiB for the program`:
  Cargo copies the launcher from `deps/` to `debug/`, away from the `<exe>.jit/` directory the runner looked for.
  The runner now reads the launcher's own manifest path, including apostrophes, even if the copy is named
  `manifest` or sits next to objects from another build.
- The JIT session is slow because of how the program is shown to LLDB: one GDB JIT registration per object with
  DWARF, 5,894 of them (the program's 134 objects and the archive members it uses, 142 MB of DWARF). The session
  recorded 11,799 stops. Run to the end with no breakpoint it is 38 s with the JIT
  loader on and 1.3 s with it off; the runner's own registration costs 0.03 s, and LLDB's indexing and parsing of
  all that DWARF about 6.5 s. An executable shows LLDB one module whose debug map points at the objects on disk,
  read when needed; doing the same in JIT mode is a change to the runner of its own.

## Conclusions

- Edit to the first LSP answer in JIT mode: 3.36 s p50 and 3.46 s p95 for body edits, 3.51 / 3.58 s for API edits,
  against 6.4–6.6 s p50 for nightly and ZRust's executable. The 5 s p95 goal is met; the 3 s p50 goal is missed by
  about 0.4 s, nearly all of it Cargo (2.5–2.7 s).
- The JIT version check took 2.76 s p50 and 3.03 s p95 in the 20-round body-edit series. Under heavier
  load its p50 was 3.40 s for body edits and 3.35 s for API edits. The 3 s p50 goal was exceeded in that
  series. The 5 s p95 goal was also exceeded for body edits. These data cannot establish time to a working LSP.
- In the 10-round series, the largest observed difference between nightly and JIT was the first launch.
- These builds use `ZRUST_BACKEND=auto`: units zjit refuses on main still go to LLVM. The strict path
  (`zjit-debug`) on rust-analyzer waits for T43's open PRs; T46 repeats this measurement there, without the LLVM
  library.
- What is left in Cargo's 2.4 s is mostly rustc's frontend on the `rust_analyzer` library (metadata, macro
  expansion, monomorphization), not code generation.
- Debugging in JIT mode works on rust-analyzer (breakpoints, source backtraces), but starting it under LLDB takes
  42 s against 4–7 s for an executable: one debugger stop per registered object.

## Commands

```sh
# Environment: nightly-2026-11-24 first in PATH, mise shims removed, offline Cargo home.
export RUSTC=$ZRUST/bin/zrust-rustc ZRUST_RUSTC=$(rustup which rustc --toolchain nightly-2026-11-24) \
       ZRUST_INCREMENTAL=always CARGO_NET_OFFLINE=true
# Executable:
CARGO_TARGET_DIR=$T/aot cargo build --frozen -j16 -p rust-analyzer --bin rust-analyzer
# JIT:
CARGO_TARGET_DIR=$T/jit RUSTFLAGS="-C prefer-dynamic -C linker=$ZRUST/bin/zrust-jit-ld" \
    cargo build --frozen -j16 --target aarch64-apple-darwin -p rust-analyzer --bin rust-analyzer
# Nightly: RUSTC=$ZRUST_RUSTC, its own target directory.
# Each round: write the edit, time `cargo build`, then time the first `rust-analyzer --version` and check its marker.
```

The rustc split used `RUSTC_WRAPPER` set to a script that runs `"$@"`, adds `-Ztime-passes` when `--crate-name` is
`rust_analyzer`, and appends the crate name and the elapsed time of each run to a log.

The LSP rounds ran `python3 lsp_probe.py <rust-analyzer> <project>` from the project, a Cargo package `probe` with an
empty `[workspace]` and this `src/main.rs`:

```rust
/// The answer the probe asks rust-analyzer about.
fn answer() -> u32 {
    42
}

fn main() {
    let n = answer();
    let _ = n;
}
```
