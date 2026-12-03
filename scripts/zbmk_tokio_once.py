#!/usr/bin/env python3
"""One clean tokio test build of a single variant, for zbmk to measure.

Usage: zbmk_tokio_once.py VARIANT

Environment:
  ZBMK_TOKIO      required, a tokio checkout (the same pin as docs/BENCH_TOKIO.md)
  ZBMK_TOKIO_OUT  directory for Cargo target dirs and logs (default: <repo>/.tools/tokio-out)

VARIANT is one of the names in scripts/bench_tokio.py (`stock`, `nightly`, `zrust`, …).
The command is the same: `cargo test -p tokio --features full --lib --tests --no-run`.
This script does not record target-directory size itself; zbmk measures wall time,
CPU and peak RSS of this process tree.
"""

from __future__ import annotations

import importlib.util
import os
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO = HERE.parent


def load_bench_tokio():
    path = HERE / "bench_tokio.py"
    spec = importlib.util.spec_from_file_location("bench_tokio", path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        sys.stderr.write("usage: zbmk_tokio_once.py VARIANT\n")
        return 2
    name = argv[0]
    tokio = os.environ.get("ZBMK_TOKIO")
    if not tokio:
        sys.stderr.write("zbmk_tokio_once: set ZBMK_TOKIO to a tokio checkout\n")
        return 2
    bt = load_bench_tokio()
    if name not in bt.VARIANTS:
        sys.stderr.write(f"zbmk_tokio_once: unknown variant {name!r}\n")
        return 2
    variant = dict(bt.VARIANTS[name])
    tokio_path = Path(tokio).expanduser().resolve()
    if not tokio_path.is_dir():
        sys.stderr.write(f"zbmk_tokio_once: not a directory: {tokio_path}\n")
        return 2
    out = Path(os.environ.get("ZBMK_TOKIO_OUT", REPO / ".tools" / "tokio-out"))
    out.mkdir(parents=True, exist_ok=True)
    if variant.get("zrust"):
        rustc_path = bt.wrapper(REPO)
        if rustc_path is None:
            sys.stderr.write(
                "zbmk_tokio_once: build ZRust first (zig-out/bin/zrust-rustc is missing)\n"
            )
            return 2
        rustc = str(rustc_path)
    else:
        rustc = bt.toolchain_rustc(variant["toolchain"])
    if variant.get("prebuilt"):
        bt.prepare_prebuilt(variant, rustc, tokio_path, out, name, bt.DEFAULT_CAP_BYTES)
    target = out / f"target-{name}-{os.getpid()}"
    log_path = out / f"build-{name}-{os.getpid()}.log"
    build_s, cpu_s, rc, _peak, aborted = bt.build(
        variant, rustc, tokio_path, target, out, bt.DEFAULT_CAP_BYTES, log_path
    )
    if os.environ.get("ZBMK_TOKIO_KEEP_TARGET") != "1":
        shutil.rmtree(target, ignore_errors=True)
    if aborted:
        sys.stderr.write(f"zbmk_tokio_once: aborted: {aborted}\n")
        return 1
    sys.stderr.write(f"zbmk_tokio_once: {name} wall={build_s:.3f}s cpu={cpu_s:.3f}s rc={rc}\n")
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
