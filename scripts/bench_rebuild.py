"""Alternate rust-analyzer body-edit rebuilds between zrust installs, each in its own target, and time the edited
library's own rustc passes (`-Ztime-passes` for that crate alone) beside the whole build.

The setup, the edit and the version check are `bench_lsp.py`'s. Wait for the machine to be quiet before starting:
the script does not."""
import argparse
import json
import re
import subprocess
import time
from pathlib import Path

import bench_lsp

# Passes only for the crates `PROFILE` names; every other rustc runs as it is.
WRAPPER = r"""#!/bin/bash
case " $* " in *" --emit=dep-info,metadata "*) exec "$@";; esac
case " $* " in *" --emit="*) ;; *) exec "$@";; esac
printf "%s\n" "$@" > "$LIVE/$$.args"
export ZRUST_CACHE_VERBOSE=$LIVE/$$.reuse
if printf "%s\n" "$@" | grep -qxE "$PROFILE"; then exec "$@" -Ztime-passes 2> >(tee "$LIVE/$$.log" >&2); fi
exec "$@"
"""
PASS = re.compile(r"^time:\s+([0-9.]+);.*\t(\S+)$", re.M)
PASSES = ("total", "codegen_crate", "link", "finish_ongoing_codegen", "incr_comp_finalize_session_directory")


def passes(log_text):
    """Seconds of each top-level pass rustc's `-Ztime-passes` printed, by name."""
    return {name: float(seconds) for seconds, name in PASS.findall(log_text)}


def crate_type(args_text):
    args = args_text.split("\n")
    return args[args.index("--crate-type") + 1]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--checkout", type=Path, required=True, help="rust-analyzer at bench_lsp's commit")
    p.add_argument("--variant", action="append", required=True, help="name=zrust install prefix, two or more")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--rounds", type=int, default=12)
    p.add_argument("--crate", default="rust_analyzer", help="regex of the crate names to time")
    a = p.parse_args()
    variants = [v.split("=", 1) for v in a.variant]
    # A variant's name is the name of its directory under --out, so it must not lead anywhere else.
    for variant in variants:
        if len(variant) != 2 or not re.fullmatch(r"[A-Za-z0-9_-]+", variant[0]):
            raise SystemExit(f"--variant {'='.join(variant)!r}: expected name=prefix, the name of letters, digits, - and _")
    out_root = a.out.resolve()
    out_root.mkdir()
    setups = {}
    for name, prefix in variants:
        out = (out_root / name).resolve()
        out.mkdir()
        bench_lsp.prepare(out, a.checkout.resolve(), Path(prefix).resolve(), Path(prefix).resolve())
        (out / "wrapper").write_text(WRAPPER)
        cmd, env, binary = bench_lsp.config(out, "jit", native=True)
        setups[name] = (out, cmd, dict(env, PROFILE=a.crate), binary)
    rows = []

    def run(name, step, index):
        out, cmd, env, binary = setups[name]
        live = out / f"{step}-{index}"
        live.mkdir()
        marker = bench_lsp.edit(out / "jit", out / "snapshot", step, index)
        start = time.perf_counter()
        with (live / "cargo").open("wb") as log:
            subprocess.run(cmd, cwd=out / "jit", env=dict(env, LIVE=str(live)), stdout=log, stderr=log, check=True)
        wall = time.perf_counter() - start
        built, = (out / "jit").glob(str(binary.relative_to(out / "jit")))
        version = subprocess.check_output([built, "--version"], text=True).strip()
        if marker not in version:
            raise SystemExit(f"{name} {step} {index}: the program says {version!r}, not {marker!r}")
        row = dict(variant=name, step=step, index=index, build=round(wall, 3))
        for log in live.glob("*.log"):
            kind = crate_type(log.with_suffix(".args").read_text())
            found = passes(log.read_text())
            row.update({f"{kind}_{key}": found.get(key) for key in PASSES})
        row["reuse"] = " | ".join(
            line.strip() for f in sorted(live.glob("*.reuse")) for line in f.read_text().splitlines() if "reused" in line
        )
        rows.append(row)
        print(json.dumps(row), flush=True)
        (out_root / "rows.json").write_text(json.dumps(rows, indent=1))

    for name, _ in variants:
        run(name, "cold", 0)
    for r in range(1, a.rounds + 1):
        # Each variant goes first in every other round, so that a slow spell of the machine falls on both.
        for name, _ in variants if r % 2 else variants[::-1]:
            run(name, "body", r)


if __name__ == "__main__":
    main()
