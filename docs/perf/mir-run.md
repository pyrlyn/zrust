---
title: Time to checked exit with a MIR interpreter and one hot ZJIT leaf
tags:
  - zrust
  - research
---

# Time to checked exit with a MIR interpreter and one hot ZJIT leaf

## Findings

The short CLI finished in 50.49 ms with the interpreter. It never triggered compilation. Compute finished in 57.46 ms with promotion and 81.02 ms with interpretation alone. The ready stock executable was still the fastest way to rerun unchanged code. The source advantage here comes mainly from avoiding object and launcher preparation, linking and a costly first launch of new files. The harness cannot attribute the large first-launch penalty to a particular OS or security service. These are two scalar fixtures on one machine. They say nothing about rust-analyzer or general Rust applications.

### Command to checked exit

Each cell gives the median in milliseconds and [minimum–maximum] over 7 matched rounds per workload. Of 26 measured groups, 12 failed the CPU guard. The preparation row is the build component of cold, already included in the first row for each workload. The eighth attempted round failed admission on compute and subsequent windows remained busy. The tables stop at the seven complete rounds. No application artifact survives in the MIR modes.

| Workload and starting state | Stock | Strict | Interpreter | Tiered |
| --- | ---: | ---: | ---: | ---: |
| Short, cold | 254.0 [234.5–263.9] | 432.8 [347.0–510.4] | 50.5 [47.6–54.5] | 49.6 [48.7–54.3] |
| Short, artifact preparation alone | 170.4 [154.8–184.7] | 244.7 [163.0–326.2] | — | — |
| Short, ready launch | 4.9 [4.2–5.8] | 13.5 [12.6–14.8] | — | — |
| Short, prepared source | 244.9 [237.9–248.9] | 287.4 [247.2–380.7] | 48.4 [47.9–51.5] | 49.7 [48.2–53.8] |
| Short, edited source | 247.9 [238.0–356.8] | 292.8 [247.0–372.1] | 49.0 [47.6–53.0] | 48.7 [47.6–49.9] |
| Compute, cold | 264.1 [251.4–353.2] | 352.4 [283.6–517.8] | 81.0 [76.4–85.3] | 57.5 [52.8–58.0] |
| Compute, artifact preparation alone | 173.9 [163.2–191.4] | 159.0 [94.5–329.6] | — | — |
| Compute, ready launch | 6.1 [5.5–7.8] | 17.3 [16.1–18.6] | — | — |
| Compute, prepared source | 249.2 [239.1–252.7] | 235.3 [181.7–383.3] | 82.3 [78.6–84.9] | 54.2 [50.8–56.2] |
| Compute, edited source | 263.4 [248.7–375.4] | 244.8 [170.9–383.3] | 81.7 [78.6–83.9] | 54.2 [51.7–62.2] |

### Synchronous switch and steady execution

The first 32 calls were interpreted. Entry 33 returned through the native pointer. All accepted tiered compute launches saw 19,969 completed native calls. Short and interpreter-only launches saw zero.

| Compute metric | Median [minimum–maximum] |
| --- | ---: |
| ZJIT attempt to completion, ms | 0.091 [0.083–0.116] |
| Full pause to steady marker, ms | 0.099 [0.091–0.134] |
| Remaining interpreted loop, ms | 29.880 [29.277–31.661] |
| Remaining tiered loop, ms | 3.893 [3.759–4.045] |
| Interpreter, ns per remaining call | 1496.29 [1466.14–1585.51] |
| Tiered, ns per remaining call | 194.94 [188.26–202.58] |
| Ready stock, estimated ns per extra call | 76.44 [67.16–78.85] |
| Ready strict, estimated ns per extra call | 186.17 [175.45–206.67] |

The pause was small relative to the saved loop time on this workload. Keep the single synchronous attempt for now. The cost of unprofitable promotion remains a risk for shorter loops.

### Where cold time went

Medians in milliseconds except where marked. Preparation includes the binary decode and validation. The first-step column starts at the prepared marker. The peak is dominated by the compiler. The runner column isolates the process holding the VM and executable mapping.

| Workload | Mode | Frontend residual | Export | Prepare | To step (µs) | Execution | Runner MiB | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| short | interp | 41.305 | 4.331 | 0.118 | 7.416 | 0.005 | 2.547 | 86.250 |
| short | tiered | 40.406 | 4.450 | 0.122 | 7.042 | 0.004 | 2.547 | 86.188 |
| compute | interp | 40.613 | 4.583 | 0.127 | 7.000 | 29.932 | 2.578 | 87.516 |
| compute | tiered | 42.752 | 4.335 | 0.130 | 6.750 | 4.075 | 3.094 | 87.562 |

The next table uses instrumented probes for compiler phases and ordinary cold rows for the last two columns. All time columns are milliseconds. The launch column includes the program through exit. The ready launches above show the same artifact on its second invocation.

| Workload | Mode | Expand | Resolve | Analysis | Mono | Backend | Link | Launch | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| short | stock | 6.0 | 1.0 | 3.0 | 1.0 | 1.0 | 124.0 | 78.02 | 85.92 |
| short | strict | 6.0 | 1.0 | 3.0 | 1.0 | 8.0 | 162.0 | 184.08 | 78.77 |
| short | interp | 5.0 | 1.0 | 2.0 | 1.0 | 4.0 | 0.0 | — | 86.25 |
| short | tiered | 5.0 | 1.0 | 2.0 | 1.0 | 4.0 | 0.0 | — | 86.19 |
| compute | stock | 6.0 | 1.0 | 4.0 | 1.0 | 1.0 | 121.0 | 86.50 | 88.34 |
| compute | strict | 6.0 | 1.0 | 4.0 | 1.0 | 8.0 | 91.0 | 187.43 | 80.48 |
| compute | interp | 5.0 | 1.0 | 2.0 | 1.0 | 4.0 | 0.0 | — | 87.52 |
| compute | tiered | 5.0 | 1.0 | 2.0 | 1.0 | 4.0 | 0.0 | — | 87.56 |

## Reproduce

Use the [runner contract and verification commands](../MIR_RUN.md). From a clean checkout on Apple Silicon, with a new output directory, run the following.

```sh
mise install
mise run build
mise run test-mir
mise run check-mir-backend -- --summary all
mise run bench-mir -- --out target/my-mir-run --rounds 7
```

The [initial benchmark revision](https://github.com/pyrlyn/zrust/tree/3b3351b8790a42554a1e0c3a99899201a0dce7ea) starts at [caa205c](https://github.com/pyrlyn/zrust/commit/caa205cc86942d87a6fd0f23d77e49ce931b2b69). The [host record](mir-run/host.json) includes binary and fixture digests. This run used a 16-core M3 Max with 64 GiB on macOS 27.0.1 (26A434), Zig 0.17.1, [ZJIT 0.4.0](https://github.com/pyrlyn/zjit/tree/bb4c7bb90755d8167e7281e4f34a9f789683aaf2), rustc 1.102.0-nightly 20fe935d50367c0ff8872c2ebfa050c5c99d9201 and Cargo ae8f06eb4. Cargo builds the shim. Application measurements launch compilers directly.

The recorded run requested eight rounds. After two complete rounds the idle wait expired. The [continuation](https://github.com/pyrlyn/zrust/tree/e2589e73319e630a43f5ba2987a00d0e6cdc41ed) adds a hardened-runtime test, a longer wait and resumption. The runner, shim, measurement functions, admission thresholds and inputs stayed the same. For an interrupted series, pass `--continue-from target/my-mir-run` with a fresh `--out` path. The harness checks the recorded host, flags and digests before importing rows. Here windows 0–300 came from the original run, then the continuation ran through window 746. With the eighth round still waiting, a seven-round invocation reading the same partial data produced the summary. The raw file includes all measured groups, including the rejected eighth attempt.

The [host build](mir-run/host-prep.txt) took 37.89 s wall time and peaked at 1,464,877,056 bytes in a separate, unpaired setup observation. To reproduce, extract `git archive 3b3351b` into an empty directory and run `/usr/bin/time -lp mise run build-mir` there with the already installed tools and warm global Zig package cache. The local Zig cache, shim target and install prefix start empty. This is a one-time tool installation cost under background load, outside the per-application samples.

[Raw launches](mir-run/raw.csv), [CPU windows](mir-run/windows.csv) and [summary with min, median and max](mir-run/summary.csv) come from [bench_mir.py](../../scripts/bench_mir.py). Times in the CSV files are nanoseconds and RSS is bytes. Blank fields mean the phase was absent or unobserved.

## Work and controls

- [Short](../../tests/mir/short.rs) calls the leaf once and exits 42. [Compute](../../tests/mir/compute.rs) makes 20,001 calls with 64 inner iterations and exits 74. Changing only `x + 17` to `x + 18` before starting the clock produces 43 and 107 respectively. Every launch must return the known code and empty stdout. The [differential tests](../../scripts/test_mir.py) use the pinned compiler as the oracle.
- All modes use [one profile](../../scripts/mir_common.py), including explicit `-Cpanic=abort`, `-Coverflow-checks=no` and debug assertions on. The stock column is an unoptimized single-file dev comparison with these overrides. It does not measure default Cargo dev overflow handling. There are no third-party application dependencies.
- **Stock** invokes the pinned rustc and starts the linked executable. **Strict** invokes `ZRUST_BACKEND=zjit-debug zrust rustc` with `-Clinker=…/zrust-jit-ld`, then runs its launcher. The harness requires a manifest and checks the [existing audit](../../scripts/backend_audit.py) on every build. Both request `-Cincremental=inc` in their own directory. The strict driver's existing incremental decision stays in place. Both use static sysroot libraries. The pinned dynamic std pulled in panic_unwind and rustc refused it with this abort profile. The strict launcher still links objects and archive members in memory on each start.
- **Interpreter** passes `--no-jit`. **Tiered** uses one synchronous attempt at 32 entries. Both trace events. The shim reads sysroot metadata in both modes. There is no compilation of std for the application, process-wide MIR cache or persisted machine code. These runs include creation and teardown of a fresh host process, including rustc, and all post-start JIT work.
- **Cold** starts with a new directory containing only the source. Compiler tools, the pinned sysroot, ZRust binaries and the shim are already installed. OS caches are not purged. The clock starts immediately before the first spawn and ends after checking status and stdout. It includes both processes and the gap between them when a build precedes the launch. File creation and the body edit are outside the clock.
- **Ready** launches the artifact produced by the cold build again without invoking a compiler. Only stock has a ready linked application. The strict row still pays launcher and in-memory linker costs. **Prepared** repeats the source command, retaining the previous binary or launcher, objects, manifest and incremental directory where present. This is a compiler invocation even when the source is unchanged. The MIR modes have only their already built host and repeat the checks. **Edit** keeps that state and reruns the source command on the changed body.
- Each workload rotates the four modes by round. The order of the two workloads alternates. Admission requires at least 75% aggregate idle CPU over the preceding second and 70% across the whole group including the benchmark. CPU ticks come from Darwin host statistics. A failed group is retained with `accepted=0` and repeated in full. No duration outliers are trimmed. Background activity, filesystem checks and process startup can still affect the results. This is a shared developer workstation.

## Timing boundaries

The MIR trace reports a frontend residual (time inside the runner through rustc exit, minus the nested export), export (mono collection through binary encoding), decode/validation/preparation, the interval to first dispatch and execution through result. The residual includes spawn, compiler startup, checks, transfer and teardown. Trace printing contributes to the intervals. The runner's internal clock excludes its own process startup and final exit. The outer clock includes both.

Separate fresh `phases` groups use a shell wrapper and `-Ztime-passes`. Their totals stay out of latency comparisons. [The existing phase parser](../../scripts/bench_cold.py) groups rustc's millisecond-resolution counters. Its analysis column covers coherence, type and MIR checks. The backend callback includes MIR export for the VM and native object work for strict. The stock link phase includes the platform linker. The strict link phase prepares the launcher. In-memory linking remains part of its launch time. No application link runs on the interpreter path. The counters overlap or omit work and cannot be summed into wall time.

Steady time in the VM spans the threshold return through exit, including 19,969 more calls, caller work, loop control and trace overhead. For the ready controls, a separate `scaled` build changes only the loop count to 220,001, checks exit 138, warms the executable once, then times a launch. Subtracting the paired ready launch with 20,001 calls estimates the cost of 200,000 extra calls. This estimate includes launch jitter. Peak RSS is the maximum reported by Darwin wait4 across commands, including waited children. It is not a simultaneous sum. The MIR trace also samples the runner and its completed compiler child separately.
