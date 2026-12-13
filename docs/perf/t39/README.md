# T39. Auto cache provider startup

On macOS arm64, 2026-12-13. Baseline b3d9c5f514483949b7641cb476b80c015c2893c7
is labelled zrust. The external installation (base) is cb6e7da82ef383bc048cf99b06e8dad6d69ed9e0.
The T37 harness was eeb89088247a0816525d3653e29e97798e4e4826. Paths and stores were private to
each pair. The object cache is opt-in. These measurements say nothing about default cache-off speed.

| CLI dev, ms, five alternating rounds | Baseline median [min, max] | Candidate median [min, max] | Candidate change |
|---|---:|---:|---:|
| Different directories, first build | 412.6 [382.2,428.9] | 390.0 [378.7,451.2] | −5.5% |
| Different directories, second | 286.8 [283.0,303.1] | 269.0 [256.3,285.9] | −6.2% |
| Same sources, first build | 431.6 [404.7,450.4] | 392.5 [358.4,404.4] | −9.1% |
| Same sources, second | 290.6 [277.9,338.8] | 274.8 [273.7,322.9] | −5.4% |

Each target started empty. Different paths missed 22/22 units on both builds. With the same
source path the second build retrieved 22/22 in every round. Use audit.totals.cache because
the shim file counters omit streamed object messages. The candidate eliminated all LLVM
loads and version requests here (one each per baseline process). Unstripped and stripped
program sizes did not improve. Median combined allocated bytes at the end were 3,477,504
(different paths) and 3,362,816 (same) on both sides, counting hard links once. RSS stayed
near 110 MiB. Runtime includes process launch and was noisy. The source copies were in
distinct directories, not Git worktrees. No source-path normalization was attempted.

## Reproduce

Use mise install and mise run build -- -j1 in each checkout. Run these in the T37 checkout
with the baseline zig-out and CANDIDATE pointing at the T39 zig-out.

```sh
mise run bench-cargo -- --out "$OUT/two" --base "$CANDIDATE" --tools zrust base --cases cli --profiles debug --cross
mise run bench-cargo -- --out "$OUT/warm" --base "$CANDIDATE" --tools zrust base --cases cli --profiles debug --cross --same-sources
mise run bench-cargo -- --out "$OUT/functional39" --tools base --base "$CANDIDATE" --runs 1 --profiles debug --check
mise run bench-cargo -- --out "$OUT/opt39" --tools base --base "$CANDIDATE" --runs 1 --profiles release --cases cli --cross --same-sources
```

The matching JSONL files and host records are alongside this file. Functional runs passed
link/run, workspace edits, panic cleanup, source breakpoint and profile switch. Release
still requested LLVM and its second build used both cached units. In this checkout run
`mise run test-object-cache` (12 passed) and `mise run test-cache-providers` (cold/warm
without the library and strict rejection after LLVM fallback). The four differential
programs matched via auto and LLVM. Strict native declined two. See diff.txt. The existing
difftest usage string was rejected by mise 2026.12.1. A temporary mise task ran
`python3 -B scripts/difftest.py --seed 1 --count 4 --jobs 1`.

Review fix (warm fallback): the first version repeated the native attempt on every warm
auto fallback before checking the LLVM entry. A refusal now leaves a mark, so a warm build
goes straight to the LLVM entry. `tests/support/cache-provider-segregation.sh` checks the
mark, the warm hit and a mark whose object was trimmed. A/B on the six refused modules of
`tests/zjit-refusals` (one zrust-codegen process per module, warm, 40 alternating hyperfine
runs each, 1 thread, shared host): p50 changed by −3.9, −3.2, −4.7, +1.0, −6.9 and −0.9 %
(29–31 ms before), objects byte-identical. The modules are 46–153 KB; larger units refuse
later and save more. A warm fallback hit still costs about 30 ms against 11 ms for a native
hit, almost all of it loading LLVM to compute the LLVM key's salt: the next step. A hit on an LLVM object keeps
the library and LLVM version in its key. The next performance target is safe reuse across
paths without stale debug maps.

## Hits and misses per provider (review)

One zrust-codegen process, `ZRUST_BACKEND=auto`, 1 thread, warm page cache, 30 hyperfine
runs each, macOS arm64 M3 Max on a shared host. Native: the non-refused CGU of
`tests/zjit-refusals/isb_collision.rs`; fallback: its refused CGU (50 KB). Before is
098017d, after is the warm-fallback fix. Milliseconds, p50 / p95.

| Case | Before | After |
|---|---:|---:|
| Native, no cache | 7.63 / 9.80 | 7.30 / 9.42 |
| Native miss | 11.34 / 20.64 | 10.60 / 12.34 |
| Native hit | 10.90 / 12.32 | 9.29 / 10.81 |
| Fallback, no cache | 27.47 / 30.66 | 28.64 / 32.15 |
| Fallback miss | 33.32 / 37.41 | 32.91 / 35.49 |
| Fallback hit | 29.20 / 32.60 | 27.90 / 34.66 |

On units this small a hit costs more than compiling natively without the cache: the salt
hashes the 3 MB executable and the fetch clones a file. A fallback hit still loads LLVM for
its key. The cache pays off only on larger units; it stays opt-in.
