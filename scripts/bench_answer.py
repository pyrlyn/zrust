"""Compare two native debug builds with the same unsaved document probe. Trace separately."""
import argparse
import json
import os
import re
import subprocess
from pathlib import Path
import shutil
import statistics

import backend_audit
import bench_cold as cold
import bench_growth as growth
import bench_lsp as lsp


def trace(out, config):
    generator = out / "native/bin/zrust-codegen"
    generator.rename(generator.with_suffix(".real"))
    generator.write_text(cold.CODEGEN_WRAPPER.replace("codegen-time", "$TRACE_UNIT.time"))
    generator.chmod(0o700)
    (out / "wrapper").write_text(cold.PHASES_WRAPPER.replace('exec "$@" -Z', 'export TRACE_UNIT=$$\nexec "$@" -Z'))
    os.environ["ZRUST_TRACE_LINK"] = "1"
    config[1]["ZRUST_TRACE_OBJECTS"] = "1"
    row, root, _ = cold.sample(out, "jit", "sources", 0, config, timings=True)
    check_cold(row)
    report = max(root.glob("target/**/cargo-timings/cargo-timing-*.html"))
    data = cold.units(report.read_text())
    (out / "units.json").write_text(json.dumps(data, indent=2) + "\n")
    (out / "trace.json").write_text(json.dumps(row, indent=2) + "\n")
    read_trace(out)


def union_ns(intervals):
    elapsed = end = 0
    for start, stop in sorted(intervals):
        if stop < start:
            raise ValueError("negative trace interval")
        elapsed += max(0, stop - max(start, end))
        end = max(end, stop)
    return elapsed


def activity(events):
    result = dict(object_count=len(events), object_bytes=sum(e[4] for e in events))
    for name, a, b in (("lower", 0, 1), ("pack", 1, 2), ("write", 2, 3), ("active", 0, 3)):
        result[name + "_s"] = union_ns((e[a], e[b]) for e in events) / 1e9
    return result


def read_trace(out):
    live = out / "jit-sources-0-timings"
    rows = []
    intervals = []
    for args in sorted(live.glob("*.args")):
        flags = args.read_text().splitlines()
        if "--crate-name" not in flags:
            continue
        name = flags[flags.index("--crate-name")+1]
        if name not in ("rust_analyzer", "hir_ty", "ide", "ide_assists"):
            continue
        log = args.with_suffix(".log").read_text(errors="replace")
        times = dict(line.split() for line in args.with_suffix(".time").read_text().splitlines())
        kind = cold.unit_kind(flags, True)
        events = [tuple(map(int, e)) for e in re.findall(r"^zrust-object-ns (\d+) (\d+) (\d+) (\d+) (\d+)$", log, re.M)]
        entries = backend_audit.read(log.splitlines())
        if not events or len(entries) != 1 or len(events) != entries[0]["native"]:
            raise RuntimeError(f"incomplete native trace in {args}")
        for start, lowered, packed, end, size in events:
            intervals.append(dict(crate=name, kind=kind, start=start, lowered=lowered, packed=packed, end=end, size=size))
        rows.append(dict(crate=name, kind=kind, **cold.passes(log), **activity(events),
                         native_wall=times["real"], **{k: v for v, k in cold.PASS.findall(log)
                                                       if k in ("link_rlib", "run_linker", "finish_ongoing_codegen")}))
    cold.write(out / "intervals.csv", intervals)
    cold.write(out / "passes.csv", rows, sorted(set().union(*rows)))
    print((out / "passes.csv").read_text(), (live / "editor").read_text()[:400])


def check_cold(row):
    if row["reused"] or row["cache"] or row["install"] or not row["native"] or row["rustc"] != row["success"]:
        raise RuntimeError("missing evidence of a strictly cold build")


def check_tools(out):
    evidence = []
    for installation in ("base", "native"):
        for tool in ("zrust-codegen", "zrust-jit", "zrust-jit-ld"):
            path = Path(installation) / "bin" / tool
            libs = subprocess.check_output(["otool", "-L", path], cwd=out, text=True)
            imports = subprocess.check_output(["nm", "-u", path], cwd=out, text=True)
            if re.search("llvm|orcjit|orc::", libs + imports, re.I):
                raise RuntimeError(f"unexpected provider in {path}")
            evidence.append(libs + "No LLVM or ORC imports found.\n")
    (out / "artifacts.txt").write_text("".join(evidence))


def compare(out, configs, rounds, experiment, cold_only, pairs=None):
    baseline, candidate = configs
    if experiment:
        configs[candidate][1][experiment] = "1"
    rows, prepared = [], []
    if not cold_only:
        for mode, config in configs.items():
            prepared += cold.prepare_sets(out, mode, config, {"crates": []})
            cold.write(out / "prepared.csv", prepared)
    indices = pairs(out, rounds) if pairs else range(1, rounds + 1)
    for index in indices:
        for mode in cold.order([baseline, candidate], index - 1):
            config = configs[mode]
            for scenario in (["sources"] if cold_only else ["sources", "noop", "body", "api", "crates"]):
                before = os.getloadavg()[0]
                if scenario in ("sources", "crates"):
                    row, root, _ = cold.sample(out, mode, scenario, index, config)
                    row["symbol"] = f"probe_{mode}_{scenario}_{index}"
                    if scenario == "sources":
                        check_cold(row)
                else:
                    # A noop must keep the exact marker of the cold build.
                    row = lsp.sample(out, mode, scenario, index + rounds if scenario == "body" else index,
                                     config, previous=f"-zr{index}")
                    row["scenario"] = row.pop("step")
                    row.pop("index")
                    row.update(round=index, install=0)
                row.update(server=row["init"] + row["request"], kind=lsp.FUNCTION_KIND,
                           bytes=growth.target_bytes(root), load_start=round(before, 2),
                           load_end=round(os.getloadavg()[0], 2))
                rows.append(row)
                cold.write(out / "answers.csv", rows)
                print(mode, index, scenario, round(row["total"], 3), flush=True)
            shutil.rmtree(root)
    if pairs:
        rows = [row for row in rows if row["round"] in pairs.kept]
    summary = []
    for scenario in dict.fromkeys(r["scenario"] for r in rows):
        for mode in configs:
            group = [r for r in rows if r["scenario"] == scenario and r["mode"] == mode]
            for field in ("build", "server", "total", "bytes"):
                values = [r[field] for r in group]
                summary.append(dict(scenario=scenario, mode=mode, metric=field, n=len(values),
                                    median=statistics.median(values), low=min(values), high=max(values)))
    cold.write(out / "summary.csv", summary)


def main(*, pairs=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=4)
    parser.add_argument("--trace", action="store_true")
    parser.add_argument("--home", type=Path)
    parser.add_argument("--experiment", choices=["ZRUST_TRY_DEP_JOBS", "ZRUST_TRY_BIN_UNITS"])
    parser.add_argument("--cold-only", action="store_true")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("expected a positive round count")
    os.environ.pop("ZRUST_TRACE_LINK", None)
    if args.home:
        os.environ["CARGO_HOME"] = str(args.home.resolve())
    out = args.out.resolve()
    out.mkdir()
    lsp.prepare(out, args.checkout, args.prefix, args.base)
    check_tools(out)
    configs = {mode: lsp.config(out, mode, native=True) for mode in ("current", "jit")}
    if args.trace:
        if args.experiment:
            configs["jit"][1][args.experiment] = "1"
        trace(out, configs["jit"])
    else:
        compare(out, configs, args.rounds, args.experiment, args.cold_only, pairs)


if __name__ == "__main__":
    main()
