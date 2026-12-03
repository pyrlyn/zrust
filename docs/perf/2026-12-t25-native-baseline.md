# T25: cold provider baseline on Dec 3, 2026

This is a diagnostic baseline, not a controlled speed comparison or a measurement of the 200 MB storage goal.
The measured ZRust revision is `ce8d8c1e12d1a0d1495f85cddd7e344ff51a825e`, after adding provider and refusal
accounting. The native backend is still mixed where required; see [T25](../../plan/T25/task.md).

## Toolchain and environment

Apple Silicon macOS 27.0.1; pinned rustc `1.102.0-nightly (20fe935d5 2026-11-23)`, host
`aarch64-apple-darwin`, stock rustc LLVM 23.1.6 (distinct from ZRust's LLVM 22 provider). The ZJIT dependency
remained at v0.4.0. The local build used `nice -n 15 mise run build -- -j2`; the selected fixtures each requested
`-Ccodegen-units=1`, `-Cdebuginfo=2`, specified `-Copt-level`, and used one codegen worker. At the beginning of the
fixtures the 1/5/15 minute load averages were 12.56/13.53/12.41. No object cache was configured.

Installed binary SHA-256 checksums:

- `zrust`: `5ddfcad59890fafe2177e3f731189109f11e68264f1e3c035d144c7bb1624642`
- `zrust-codegen`: `0f821ef9a8d950fdf1c95f210eea3f1e18aaef5eb143e09eb4cbf46d5322d43f`
- `libzrust_shim.dylib`: `7dd6893b4255aa3952c94dcbff793b957b25fdf0395c18f361428288821c3005`
- `libzrust_codegen_llvm.dylib`: `e563ec6eadd09a3534486462c267c700851ce6d4971d2ead2645bd1eb2e1bc6f`

## Small end-to-end fixture baseline

`mise run bench-backend-audit -- --out <new-scratch-directory>` exited zero. Each successful candidate was
executed and exactly matched the pinned stock compiler's executable exit code, stdout and stderr.

| Case | Build RC | Input units | Native | LLVM compile | LLVM loads | LLVM helpers | Stock runtime parity |
|---|---:|---:|---:|---:|---:|---:|---|
| hello strict O0 | 0 | 2 | 2 | 0 | 0 | 0 | yes |
| hello auto O2 | 0 | 2 | 0 | 2 | 1 | 0 | yes |
| hello strict O2 | 1 (expected) | 2 | 0 | 0 | 0 | 0 | n/a |
| float-to-i128 wide cast auto O0 | 0 | 2 | 1 | 1 | 1 | 0 | yes |
| float-to-i128 wide cast strict O0 | 1 (expected) | 2 | 1 | 0 | 0 | 0 | n/a |
| atomics strict O0 | 0 | 2 | 2 | 0 | 1 | 1 | yes |

All six fixture contracts passed; all cache, helper-inspection and LLVM-version counters were zero. This proves
native-only *owned codegen* for the simple hello fixture, not native-only for Rust as a whole. In particular, both
atomics CGUs were native and strict compilation passed, yet LLVM generated a helper object. Optimized native
compilation and saturating float-to-i128 remain explicitly unsupported. Debug info was requested, but this run
only compares runtime behavior; debugger inspection and full debug fidelity remain separate gates.

## Current real-workload subset (Tokio)

Fresh, unmodified Tokio checkout at `0dfdc6ac20029a0c0271626379504318d4f1c7f2`, lockfile SHA-256
`4293ba00e3ec5983a9fe8b93c332ed383e60013e0acb03dc35a156cb84aad5fc`. Same three integration test targets as the
separate Cargo Slim stock experiment, but this is not a storage or timing comparison: toolchain and output-layout
conditions differ. Scratch target and build directory shared a fresh root; no existing target was changed.

```sh
export CARGO_TARGET_DIR="$TARGET" CARGO_BUILD_BUILD_DIR="$TARGET" CARGO_INCREMENTAL=1 CARGO_BUILD_JOBS=2 CARGO_TERM_COLOR=never
export RUSTC="$ZRUST/zig-out/bin/zrust-rustc" ZRUST_CODEGEN_THREADS=2 ZRUST_INCREMENTAL=always
export ZRUST_BACKEND=auto ZRUST_BACKEND_AUDIT=1 ZRUST_ZJIT_VERBOSE=2
nice -n 15 cargo +nightly-2026-11-24 test --offline --locked -p tokio --features full -vv --config profile.test.debug=2 \
    --test sync_mutex --test sync_semaphore --test sync_mpsc -- --test-threads=1
```

Both `mise run backend-audit` and `mise run zjit-coverage -- --json --require-full-refusals` succeeded on the
complete combined Cargo log. Cargo exited zero; `sync_mpsc` 107, `sync_mutex` 9 and `sync_semaphore` 33 tests
passed, **149/149**, zero failures/ignored. Single run wall 16.19 s (Cargo reports 15.16 s for build), CPU 29.27 s;
`/usr/bin/time -lp` reported 517,832,704 bytes maximum resident set size (not aggregate parallel RSS). No
performance claim: shared workstation and one run. The retained target is approximately 278 MiB allocated.

| Provider accounting | Measured |
|---|---:|
| Successful codegen process summaries | 84 |
| Entirely native observed process summaries | 37 |
| Requested CGUs | 891 |
| Native CGUs | 824 (92.48%) |
| LLVM compile requests | 67 |
| LLVM provider loads | 47 |
| LLVM helper-generation requests | 31 |
| Cache hits, helper inspection, LLVM version requests | 0 |

Refusal accounting exactly matches the provider compile count: 827 refusals in 67 CGUs, with 48 single-reason,
17 two-reason and 2 three-reason units. There were **zero incomplete reports or orphan details**. All reported
units were accounted for by native plus LLVM; the gate applies to the observed codegen processes, not to
external toolchain binaries or CGUs not started by rustc.

| Current refusal reason | CGUs | Occurrences | Sole blocker |
|---|---:|---:|---:|
| Non-scalar passed directly | 33 | 521 | 17 |
| C-variadic function | 16 | 54 | 12 |
| SIMD intrinsic family | 12 | 205 | 1 |
| Unsupported 128-bit integer operation | 8 | 21 | 3 |
| `llvm.aarch64.isb` | 6 | 6 | 5 |
| Linker-kept static | 5 | 5 | 5 |
| Narrow stack integer on Apple AArch64 | 3 | 7 | 3 |
| `bswap` | 2 | 4 | 1 |
| `ptr_mask` | 2 | 2 | 1 |
| `ctpop` of 128-bit integer | 1 | 2 | 0 |

The first bounded lowering candidate is `bswap`: pure integer permutation, a known refusal in the current
source and this fresh real workload. Supporting it alone is projected to move one of 891 CGUs (92.48% to
92.59%), not eliminate LLVM providers or materially improve target storage. Larger ABI, variadic and target
instruction gaps need dedicated correctness contracts; atomics remain a native-helper migration despite no
atomic-intrinsic first refusals in this subset. Full Tokio, additional targets, release and incremental
edit/revert remain unmeasured in this Dec 3 baseline.

## First implemented N1 increment: native byte swap

The new `tests/run-pass/bswap.rs` first reproduced a real strict-ZJIT compile error with the baseline binary:
`the intrinsic bswap is not supported by zjit`. The native lowering then added masked byte/word/half permutations
for 8/16/32/64-bit integers and reverses both 64-bit halves of 128-bit values. It uses existing ZJIT integer
operations (no dependency bump, helper calls or LLVM support). Output is stored at the source integer width;
sign extension cannot bleed into a narrow permutation. The fixture covers signed/unsigned widths, `usize`/
`isize`, both 128-bit halves, zero, all ones and double reversal.

After rebuilding, strict compilation passed with two native units, zero LLVM provider requests of every kind,
zero cache hits. The resulting executable printed `bswap ok`, matching the pinned stock executable's exit status,
stdout and stderr exactly. The new `zrust-codegen` SHA-256 is
`56f647f0f4ffa53db3b8e65e921746aeef7716c9b27902f1172b84025838494d`.
The existing multi-refusal fixture `many.rs` also compiled and ran in mixed mode; five occurrences remained
across four distinct reasons, and no `bswap` refusal remained. Updated the integration expectation accordingly.

Re-ran the same pinned Tokio three-test selection in a *different* empty scratch target, same command and flags:

| Result | Before | After byte swap | Change |
|---|---:|---:|---:|
| Runtime tests passed | 149 | 149 | 0 |
| CGUs | 891 | 891 | 0 |
| Native CGUs | 824 (92.48%) | 825 (92.59%) | +1 |
| LLVM compile requests | 67 | 66 | -1 |
| `bswap` refusal occurrences | 4 | 0 | -4 |
| Total refusal occurrences | 827 | 823 | -4 |
| LLVM helper requests | 31 | 31 | 0 |
| LLVM provider loads | 47 | 47 | 0 |
| Reported processes, entirely native | 84 / 37 | 84 / 37 | 0 |

All 149 runtime tests passed again, with zero failures or ignores; both accounting scripts exited zero with no
incomplete or orphan reports. The one-unit improvement is exactly the earlier projected count. Wall 16.33 s,
CPU 28.80 s, maximum resident set size reported by `/usr/bin/time` 519,684,096 bytes; one shared-machine run
per case does not support a speed/RSS claim. Both retained target roots are about 278 MiB allocated. This small
increment does not remove LLVM provider loads or prove native-only Tokio; the higher-impact ABI/variadic/atomic
helper tasks remain. The full cross-platform CI suite is required before merge.
