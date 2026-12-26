"""Alternate rust-analyzer body-edit rebuilds between zrust installs, each in its own target, and time the edited
library's own rustc passes (`-Ztime-passes` for that crate alone) beside the whole build.

The setup, the edit and the version check are `bench_lsp.py`'s. Wait for the machine to be quiet before starting:
the script does not. It writes `rows.csv` as it goes and `summary.csv` at the end; `--summarize rows.csv` prints the
summary of an earlier run."""
import argparse
import csv
import io
import json
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

import bench_lsp
import cargo_external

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


def summary(rows):
    """For each measure and each variant after the first: both variants' median, fastest and slowest body edit, the
    median over the rounds of this variant minus the first, and in how many rounds this variant was faster. Rows are
    `main`'s or read back from its CSV, where a pass rustc did not print is empty."""
    body = [r for r in rows if r["step"] == "body"]
    names = list(dict.fromkeys(r["variant"] for r in body))
    # Pairs are only fair when every variant ran every round once: a missing or repeated run is not a result.
    rounds = {name: sorted(int(r["index"]) for r in body if r["variant"] == name) for name in names}
    if len({tuple(found) for found in rounds.values()}) > 1 or any(len(found) != len(set(found)) for found in rounds.values()):
        raise ValueError(f"body edit rounds differ between variants, a run is missing or repeated: {rounds}")
    by = {(r["variant"], int(r["index"])): r for r in body}
    measures = [k for k in dict.fromkeys(k for r in body for k in r) if k == "build" or k.startswith(("lib_", "bin_"))]

    def value(name, index, key):
        found = by.get((name, index), {}).get(key)
        return None if found in (None, "") else float(found)

    out = []
    for name in names[1:]:
        for key in measures:
            pairs = [(value(names[0], i, key), value(name, i, key)) for v, i in by if v == name]
            pairs = [(b, c) for b, c in pairs if b is not None and c is not None]
            if not pairs:
                continue
            row = dict(measure=key, base=names[0], candidate=name, rounds=len(pairs))
            for label, values in (("base", [b for b, _ in pairs]), ("candidate", [c for _, c in pairs])):
                row.update({f"{label}_median": round(statistics.median(values), 3), f"{label}_min": min(values),
                            f"{label}_max": max(values)})
            row.update(paired=round(statistics.median(c - b for b, c in pairs), 3), faster=sum(c < b for b, c in pairs))
            out.append(row)
    return out


def program_version(binary, marker):
    """The first line of `binary --version`, which must carry exactly `marker`: a program from another round fails."""
    stdout = subprocess.run([binary, "--version"], capture_output=True, check=True, timeout=60).stdout
    cargo_external.check_version(stdout, marker)
    return stdout.decode().splitlines()[0].strip()


def write(stream, rows):
    writer = csv.DictWriter(stream, fieldnames=list(dict.fromkeys(k for r in rows for k in r)), lineterminator="\n")
    writer.writeheader()
    writer.writerows(rows)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--checkout", type=Path, help="rust-analyzer at bench_lsp's commit")
    p.add_argument("--variant", action="append", help="name=zrust install prefix, two or more")
    p.add_argument("--out", type=Path)
    p.add_argument("--rounds", type=int, default=12)
    p.add_argument("--crate", default="rust_analyzer", help="regex of the crate names to time")
    p.add_argument("--summarize", type=Path, help="print the summary of this rows.csv instead of running")
    a = p.parse_args()
    if a.summarize:
        write(sys.stdout, summary(list(csv.DictReader(io.StringIO(a.summarize.resolve().read_text())))))
        return
    if not (a.checkout and a.variant and a.out):
        p.error("--checkout, --variant and --out are needed to run")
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
        try:
            version = program_version(built, marker)
        except RuntimeError as error:
            raise SystemExit(f"{name} {step} {index}: {error}") from error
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
        with (out_root / "rows.csv").open("w") as stream:
            write(stream, rows)

    for name, _ in variants:
        run(name, "cold", 0)
    for r in range(1, a.rounds + 1):
        # Each variant goes first in every other round, so that a slow spell of the machine falls on both.
        for name, _ in variants if r % 2 else variants[::-1]:
            run(name, "body", r)
    with (out_root / "summary.csv").open("w") as stream:
        write(stream, summary(rows))


if __name__ == "__main__":
    main()
