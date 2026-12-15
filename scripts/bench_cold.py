"""Time cold starts of a pinned rust-analyzer through a checked editor response on Apple Silicon.

Every row starts in a fresh checkout with an empty target. See docs/perf/cold-start.md."""
import argparse
import csv
import json
import os
from pathlib import Path
import shutil
import statistics
import subprocess
import time

import bench_lsp
import cargo_external

BREAKDOWN_FIELDS = ("mode", "package", "version", "kind", "start", "duration", "frontend", "codegen")


def percentile(values, share):
    """The nearest-rank percentile: an observation, never a value between two."""
    ordered = sorted(values)
    return ordered[max(0, -(-len(ordered) * share // 100) - 1)]


def summarize(rows):
    groups = {}
    for row in rows:
        groups.setdefault((row["scenario"], row["mode"]), []).append(row)
    return [dict(scenario=scenario, mode=mode, runs=len(group), rustc=sorted({r["rustc"] for r in group}),
                 **{f"{name}_{label}": round(value, 3) for name in ("build", "total")
                    for label, value in (("median", statistics.median(r[name] for r in group)),
                                         ("p95", percentile([r[name] for r in group], 95)))})
            for (scenario, mode), group in groups.items()]


def order(modes, index):
    """Rotates the modes, so that no mode always runs on the caches the same other one left."""
    index %= len(modes)
    return modes[index:] + modes[:index]


def checkout(out, mode):
    """A new checkout at the same path: new files with new modification times, and no target directory."""
    root = out / mode
    if root.exists():
        shutil.rmtree(root)
    # Not copy2: it would keep the old modification times.
    shutil.copytree(out / "snapshot", root, copy_function=shutil.copy)
    return root


def units(html):
    """The units of a `cargo build --timings` report."""
    start = html.index("const UNIT_DATA = ") + len("const UNIT_DATA = ")
    return json.JSONDecoder().raw_decode(html[start:])[0]


def critical_path(data):
    """The chain of units that ends last, each waiting for the one before it (its metadata or all of it)."""
    by_index = {unit["i"]: unit for unit in data}
    waits = {}
    for unit in data:
        sections = dict(unit.get("sections") or [])
        rmeta = sections.get("frontend", {}).get("end", unit["duration"])
        for field, ready in (("unblocked_units", unit["duration"]), ("unblocked_rmeta_units", rmeta)):
            for index in unit.get(field, []):
                waits.setdefault(index, []).append((unit["start"] + ready, unit["i"]))
    unit = max(data, key=lambda unit: unit["start"] + unit["duration"])
    chain = [unit]
    while unit["i"] in waits:
        unit = by_index[max(waits[unit["i"]])[1]]
        chain.append(unit)
    return chain[::-1]


def breakdown(mode, data):
    rows = []
    for unit in data:
        sections = dict(unit.get("sections") or [])
        rows.append(dict(mode=mode, package=unit["name"], version=unit["version"],
                         kind=(unit["mode"] + unit["target"]).strip(), start=unit["start"], duration=unit["duration"],
                         **{name: round(s["end"] - s["start"], 3) if (s := sections.get(name)) else ""
                            for name in ("frontend", "codegen")}))
    return rows


def sample(out, mode, index, config, timings=False):
    cmd, env, binary = config
    name = f"{mode}-sources-{index}" + ("-timings" if timings else "")
    live = out / name
    live.mkdir()
    env = dict(env, LIVE=str(live))
    root = checkout(out, mode)
    marker = bench_lsp.edit(root, out / "snapshot", "body", index)
    with (live / "cargo").open("wb") as log:
        start = time.perf_counter()
        subprocess.run([*cmd, "--timings"] if timings else cmd, cwd=root, env=env, stdout=log, stderr=log, check=True)
        built = time.perf_counter()
        if mode != "nightly":
            binary, = root.glob(str(binary.relative_to(root)))
        symbol = "probe_" + name.replace("-", "_")
        init, request, end, version = bench_lsp.probe(binary, out / "editor", marker, symbol, live / "editor")
    row = dict(mode=mode, scenario="sources", round=index, build=built - start, init=init, request=request,
               total=end - start, version=version, **bench_lsp.account(live, "nightly" if mode == "nightly" else "jit", "cold"))
    return row, root, binary


def workspace(out, root, binary, marker, options):
    """The first definition across files of the real workspace, and when the server says it is fully ready."""
    target = Path("crates/rust-analyzer/src/version.rs")
    lines = (root / target).read_text().splitlines()
    line, = [i for i, text in enumerate(lines) if text.startswith("pub const fn version()")]
    env = dict(os.environ, PROBE_SERVER=str(binary), PROBE_ROOT=root.as_uri(), PROBE_VERSION="0.0.0" + marker,
               PROBE_LOG=str(out / "workspace.log"), PROBE_FILE="crates/rust-analyzer/src/bin/main.rs",
               PROBE_TARGET=str(target), PROBE_LINE=str(line), PROBE_TIMEOUT="600", CARGO_NET_OFFLINE="true",
               PROBE_OPTIONS=json.dumps(options), CARGO_TARGET_DIR=str(out / "workspace-target"))
    script = Path(__file__).resolve().with_name("lsp_workspace.vim")
    done = subprocess.run(["vim", "-Nu", "NONE", "-i", "NONE", "-n", "-es", "-S", script], cwd=root, env=env,
                          stdout=subprocess.PIPE, check=True, timeout=1300)
    result = {}
    for text in done.stdout.decode().splitlines():
        result.update(json.loads(text))
    return result


def write(path, rows, fields=None):
    with path.open("w") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields or rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="a clean rust-analyzer at the pinned commit")
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"), help="the ZRust installation to measure")
    parser.add_argument("--base", type=Path, help="another ZRust installation to alternate with")
    parser.add_argument("--out", type=Path, required=True, help="a directory to create")
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--workspace", action="store_true", help="also time a definition in the real workspace (minutes)")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir()
    bench_lsp.prepare(out, args.checkout, args.prefix, args.base or args.prefix)
    modes = ["nightly", *(["base"] if args.base else []), "jit"]
    configs = {mode: bench_lsp.config(out, mode, native=mode != "nightly") for mode in modes}
    rows, details = [], []
    for index in range(1, args.rounds + 1):
        for mode in order(modes, index - 1):
            row, root, _ = sample(out, mode, index, configs[mode])
            rows.append(row)
            write(out / "cold.csv", rows)
            print(mode, index, round(row["total"], 3), flush=True)
            shutil.rmtree(root)
    for mode in modes:
        _, root, binary = sample(out, mode, 0, configs[mode], timings=True)
        report = max(root.glob("target/**/cargo-timings/cargo-timing-*.html"))
        data = units(report.read_text())
        details += breakdown(mode, data)
        write(out / "units.csv", details, BREAKDOWN_FIELDS)
        print(f"{mode}: critical path", " > ".join(f"{u['name']} {u['duration']:.2f}" for u in critical_path(data)))
        if args.workspace:
            for name, options in WORKSPACES.items():
                print(mode, name, workspace(out, root, binary, "-zr0", options), flush=True)
        shutil.rmtree(root)
    (out / "summary.json").write_text(json.dumps(summarize(rows), indent=2) + "\n")
    print((out / "summary.json").read_text())


# What the server may put off: its own index, and what it runs Cargo for.
WORKSPACES = {
    "default": {"checkOnSave": False},
    "deferred": {"checkOnSave": False, "cachePriming": {"enable": False}, "procMacro": {"enable": False},
                 "cargo": {"buildScripts": {"enable": False}}},
}

if __name__ == "__main__":
    main()
