#!/usr/bin/env python3
"""Incremental-rebuild benchmark of tokio's test targets: stock rustc against ZRust.

Every variant starts from an empty target directory and runs the same Cargo command four times, five with the object cache:

    cargo test -p tokio --features full --lib --tests --no-run

1. `clean`: the first build;
2. `warm` (only with the object cache): the target directory is removed and the same sources built again, so every
   unit is encoded and handed to `zrust-codegen`, which finds all of them in the cache if the ZRMIR is deterministic;
3. `noop`: again, nothing changed;
4. `comment`: after a line comment is added at the top of one tokio source file (every span below it moves);
5. `body`: after the body of one non-generic function in that file changes as well.

The edited file is restored at the end. Only the compiler Cargo runs (`RUSTC`) and the environment differ:

* `nightly`: the pinned nightly's rustc with its LLVM backend, the reference for what rustc's incremental mode does;
* `zrust-base`: the ZRust checkout named by `--base`, LLVM only (`ZRUST_BACKEND=llvm`);
* `zrust`: this checkout, LLVM only, reusing rustc's work products;
* `zrust-cache`: the same with the object cache (`ZRUST_OBJECT_CACHE`) in the output directory, emptied first.

`--release` builds Cargo's `release` profile instead (`-O`, no incremental compilation, so only the object cache can
reuse anything).

Wall time and the CPU time of every process (user plus system) are recorded for each step, and for the ZRust variants
of this checkout the codegen units reused and the object cache's hits and misses, which the shim appends to a file per
step (`ZRUST_CACHE_VERBOSE=<file>`: Cargo replays the stderr of crates it does not rebuild, so the log would count
those again).

Usage:
    scripts/bench_tokio_incremental.py --tokio ~/src/tokio --out ~/bench-out [--runs 1] [--base ~/zrust-main] [variant ...]
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import re
import shutil
import statistics
import subprocess
import sys
import time
from pathlib import Path

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent))
import bench_tokio as base  # noqa: E402  (the clean-build benchmark's helpers)

EDITED_FILE = Path("tokio") / "src" / "sync" / "batch_semaphore.rs"
COMMENT_LINE = "// zrust incremental benchmark: a comment edit\n"
BODY_BEFORE = "        self.permits.load(Acquire) >> Self::PERMIT_SHIFT\n"
BODY_AFTER = "        std::hint::black_box(self.permits.load(Acquire)) >> Self::PERMIT_SHIFT\n"
STEPS = ["clean", "warm", "noop", "comment", "body"]

VARIANTS: dict[str, dict] = {
    "nightly": {"label": f"stock rustc {base.NIGHTLY_TOOLCHAIN}", "zrust": False, "env": {}},
    "zrust-base": {"label": "ZRust, the --base checkout, LLVM", "zrust": True, "base": True, "env": {"ZRUST_BACKEND": "llvm"}},
    "zrust": {"label": "ZRust, LLVM, work products", "zrust": True, "stats": True, "env": {"ZRUST_BACKEND": "llvm"}},
    "zrust-cache": {
        "label": "ZRust, LLVM, work products and object cache",
        "zrust": True,
        "stats": True,
        "cache": True,
        "env": {"ZRUST_BACKEND": "llvm"},
    },
}
DEFAULT_VARIANTS = ["nightly", "zrust-base", "zrust", "zrust-cache"]
FIELDS = ["variant", "label", "run", "step", "build_s", "cpu_s", "build_rc", "units", "reused", "cache_hits", "cache_misses", "notes"]

REUSE_RE = re.compile(r"zrust: \S+: reused (\d+) of (\d+) codegen units")
CACHE_RE = re.compile(r"zrust-codegen: object cache: (\d+) hits?, (\d+) miss(?:es)?")


def edit(tokio: Path, step: str) -> None:
    path = tokio / EDITED_FILE
    text = path.read_text()
    if step == "comment":
        first, rest = text.split("\n", 1)
        path.write_text(first + "\n" + COMMENT_LINE + rest)
    elif step == "body":
        if BODY_BEFORE not in text:
            raise SystemExit(f"{path} no longer has the line the benchmark edits")
        path.write_text(text.replace(BODY_BEFORE, BODY_AFTER, 1))


def restore(tokio: Path) -> None:
    subprocess.run(["git", "checkout", "--", str(EDITED_FILE)], cwd=tokio, check=True)


def counts(log_path: Path) -> tuple[int, int, int, int]:
    text = log_path.read_text(errors="replace")
    reused = units = hits = misses = 0
    for match in REUSE_RE.finditer(text):
        reused += int(match.group(1))
        units += int(match.group(2))
    for match in CACHE_RE.finditer(text):
        hits += int(match.group(1))
        misses += int(match.group(2))
    return units, reused, hits, misses


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("variants", nargs="*", default=DEFAULT_VARIANTS, help=f"any of {', '.join(VARIANTS)}")
    parser.add_argument("--tokio", type=Path, required=True, help="a clone of tokio, its sources untouched")
    parser.add_argument("--out", type=Path, required=True, help="where target directories, logs and results go")
    parser.add_argument("--runs", type=int, default=1, help="rounds of every variant, interleaved")
    parser.add_argument("--base", type=Path, help="a built checkout of ZRust, for the variant zrust-base")
    parser.add_argument("--keep", action="store_true", help="keep the target directories")
    parser.add_argument("--release", action="store_true", help="build the release profile (-O, not incremental)")
    args = parser.parse_args()
    if args.release:
        # `bench_tokio.build` reads its arguments from there.
        base.BUILD_ARGS = base.BUILD_ARGS + ["--release"]

    unknown = [name for name in args.variants if name not in VARIANTS]
    if unknown:
        parser.error(f"unknown variants: {', '.join(unknown)}")
    tokio = args.tokio.expanduser().resolve()
    out = args.out.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=True)
    if subprocess.run(["git", "diff", "--quiet", "--", str(EDITED_FILE)], cwd=tokio).returncode != 0:
        parser.error(f"{EDITED_FILE} has local changes; the benchmark edits and restores it")
    base_wrapper = base.wrapper(args.base.expanduser().resolve()) if args.base else None
    if "zrust-base" in args.variants and base_wrapper is None:
        parser.error("zrust-base needs --base, a built checkout of ZRust")
    if any(VARIANTS[name]["zrust"] and not VARIANTS[name].get("base") for name in args.variants) and not base.ZRUST_DRIVER.is_file():
        parser.error(f"build ZRust first: {base.ZRUST_DRIVER} is missing")
    rustcs = {
        name: str(base_wrapper) if variant.get("base") else str(base.wrapper(base.REPO)) if variant["zrust"] else base.toolchain_rustc(base.NIGHTLY_TOOLCHAIN)
        for name, variant in VARIANTS.items()
        if name in args.variants
    }
    head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=tokio, text=True, capture_output=True).stdout.strip()
    base.log(f"tokio {head}, variants {args.variants}, runs {args.runs}, {'release' if args.release else 'dev'} profile")

    rows: list[dict] = []
    try:
        for run in range(1, args.runs + 1):
            for name in args.variants:
                variant = dict(VARIANTS[name])
                variant["env"] = dict(variant["env"])
                target = out / f"target-{name}"
                # Only this script's own directories, so every round starts clean.
                shutil.rmtree(target, ignore_errors=True)
                if variant.get("cache"):
                    cache = out / f"object-cache-{name}"
                    shutil.rmtree(cache, ignore_errors=True)
                    variant["env"]["ZRUST_OBJECT_CACHE"] = str(cache)
                restore(tokio)
                for step in STEPS:
                    if step == "warm":
                        if not variant.get("cache"):
                            continue
                        shutil.rmtree(target, ignore_errors=True)
                    if base.free_bytes(out) < base.MIN_FREE_BYTES:
                        base.log("stop: less than 20 GiB free")
                        return 3
                    edit(tokio, step)
                    log_path = out / f"build-{name}-{run}-{step}.log"
                    stats_path = out / f"stats-{name}-{run}-{step}.txt"
                    stats_path.unlink(missing_ok=True)
                    if variant.get("stats"):
                        variant["env"]["ZRUST_CACHE_VERBOSE"] = str(stats_path)
                    elapsed, cpu, rc, _, aborted = base.build(variant, rustcs[name], tokio, target, out, base.DEFAULT_CAP_BYTES, log_path)
                    units, reused, hits, misses = counts(stats_path) if stats_path.exists() else (0, 0, 0, 0)
                    row = {
                        "variant": name, "label": variant["label"], "run": run, "step": step, "build_s": f"{elapsed:.1f}",
                        "cpu_s": f"{cpu:.1f}", "build_rc": rc, "units": units, "reused": reused, "cache_hits": hits,
                        "cache_misses": misses, "notes": aborted,
                    }
                    if rc != 0 and not aborted:
                        row["notes"] = " ".join(log_path.read_text(errors="replace").strip().splitlines()[-3:])[:300]
                    base.log(f"{name} run {run} {step}: {elapsed:.1f} s, CPU {cpu:.1f} s, rc {rc}, units {units}, reused {reused}, cache {hits}/{misses}")
                    rows.append(row)
                    if rc != 0:
                        break
                restore(tokio)
                if not args.keep:
                    shutil.rmtree(target, ignore_errors=True)
    finally:
        restore(tokio)

    csv_path = out / "bench_tokio_incremental.csv"
    with csv_path.open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=FIELDS)
        writer.writeheader()
        writer.writerows(rows)
    profile = "release" if args.release else "dev"
    (out / "bench_tokio_incremental.json").write_text(json.dumps({"time": base.now(), "tokio": head, "profile": profile, "rows": rows}, indent=2))

    print("\n| variant | step | wall, s | CPU, s | units reused | object cache hits / misses |")
    print("| --- | --- | ---: | ---: | ---: | ---: |")
    for name in args.variants:
        for step in STEPS:
            mine = [row for row in rows if row["variant"] == name and row["step"] == step and row["build_rc"] == 0]
            if not mine:
                continue
            wall = statistics.median(float(row["build_s"]) for row in mine)
            cpu = statistics.median(float(row["cpu_s"]) for row in mine)
            last = mine[-1]
            reused = f"{last['reused']:,} / {last['units']:,}" if last["units"] else "—"
            cache = f"{last['cache_hits']:,} / {last['cache_misses']:,}" if last["cache_hits"] or last["cache_misses"] else "—"
            print(f"| {VARIANTS[name]['label']} | {step} | {wall:.1f} | {cpu:.1f} | {reused} | {cache} |")
    base.log(f"results in {csv_path}")
    return int(any(row["build_rc"] for row in rows))


if __name__ == "__main__":
    sys.exit(main())
