"""Alternate strict builds on one generated workspace at a time. Count rustc behind zrust-rustc."""
import argparse
import os
import re
from pathlib import Path
import shutil
import statistics
import subprocess

import backend_audit
import bench_cold
import bench_growth
import bench_lsp


def metadata(target, name):
    header = b"rust\x00\x00\x00\x0c"
    path = max(target.glob(f"aarch*/debug/build/{name}/*/out/lib{name}-*.rmeta"), key=lambda p: p.stat().st_mtime_ns)
    data = path.read_bytes()
    archive = path.with_suffix(".rlib")
    # Apple's archive member is a Mach-O object containing the rustc stub.
    stub = subprocess.check_output(["ar", "-p", archive, "lib.rmeta"])
    start = stub.index(header)
    if not data.startswith(header) or len(data) < 40 or data[24:40] != stub[start + 24:start + 40]:
        raise RuntimeError(f"metadata mismatch for {archive}")
    return data[24:40], path.stat().st_ino, archive.stat().st_ino


def configure(out, mode, prefix, compact):
    bench_lsp.install(out / ("native" if mode == "jit" else "base"), prefix)
    config = bench_lsp.config(out, mode, native=True, package="app", binary="app")
    env = config[1]
    # The shim appends one live CGU record per compilation even on complete incremental reuse.
    del env["RUSTC_WRAPPER"]
    env.update(CARGO_HOME=str(out / "home"), ZRUST_CACHE_VERBOSE=str(out / "live"), ZRUST_REUSE_VERBOSE="1")
    if not (out / "snapshot/Cargo.lock").exists():
        compiler = env["ZRUST_RUSTC"]
        subprocess.run([Path(compiler).with_name("cargo"), "generate-lockfile", "--offline"],
                       cwd=out / "snapshot", env=env, check=True)
    if mode == "jit":
        env["ZRUST_BODY_REUSE"] = "1"
        if compact:
            env["ZRUST_REUSE_COMPACT"] = "1"
    return config


def checked_build(out, root, config, log, expected, scenario, crates, edited="c0"):
    stored = scenario.startswith("stored-")
    live = out / "live"
    live.write_text("")
    row = bench_growth.build(root, config, log, expected, require_audit=scenario != "noop")
    if stored != (row["install"] is not None):
        raise RuntimeError(f"unexpected prepared set state: {log}")
    runs = re.findall(r"^zrust: (\w+): reused ", live.read_text(), re.M)
    regular, reused, cached, _ = bench_lsp.counts(live)
    if cached or scenario == "sources" and (reused or len(runs) != crates + 1):
        raise RuntimeError(f"unexpected reuse or missing compiler evidence: {log}")
    row.update(regular=regular, reused=reused)
    audit = backend_audit.read(log.read_text().splitlines())
    if scenario == "noop":
        if runs:
            raise RuntimeError(f"unexpected rustc: {log}")
    elif not audit or edited not in runs or "app" not in runs:
        raise RuntimeError(f"missing audit, edited crate or program compilation: {log}")
    row["hits"] = row["rustc"] - len(runs)
    if row["hits"] != len(re.findall(r"^zrust-reuse c\d+ hit$", log.read_text(), re.M)):
        raise RuntimeError(f"unexpected live process count: {log}")
    if row["hits"] and not scenario.endswith("body"):
        raise RuntimeError(f"unexpected reuse: {log}")
    row["cargo_units"] = row.pop("rustc")
    row["rustc"] = len(runs)
    row["answer"] = expected.strip()
    totals = backend_audit.summarize(audit)["totals"]
    row.update(totals)
    return row, runs


def measure(out, shape, config, mode, index):
    command, env, binary = config
    uses = bench_growth.dependencies(*shape)
    for scenario in ("sources", "noop", "body", "api", "stored-body", "stored-api"):
        stored = scenario.startswith("stored-")
        if stored or scenario == "sources":
            root = bench_cold.checkout(out, mode)
        salt = 1000
        if scenario not in ("sources", "noop"):
            api = scenario.endswith("api")
            salt += index * 2 + int(api)
            source = bench_growth.library(0, [], salt)
            if api:
                source = f"pub const SALT: u64 = {salt};\n" + source.replace(f"^ {salt}", "^ SALT")
            (root / "c0/src/lib.rs").write_text(source)
        expected = bench_growth.answer(uses, salt, "m0")
        store = out / f"{mode}-sets-crates"
        active = env | {"ZRUST_CARGO_SETS": str(store)} if stored else env
        log = out / f"{mode}-{index}-{scenario}"
        row, runs = checked_build(out, root, (command, active, binary), log, expected, scenario, shape[1])
        if scenario == "body" and mode == "jit" and not row["hits"]:
            raise RuntimeError(f"expected dependent reuse: {log}")
        if shape == ("wide", 50) and scenario.endswith(("body", "api")):
            restored = 38 if mode == "jit" and scenario.endswith("body") else 0
            if row["cargo_units"] != 40 or row["hits"] != restored or len(set(runs)) != 40 - restored:
                raise RuntimeError(f"unexpected wide:50 compilation set in {log}")
        row["store_bytes"] = sum(p.stat().st_size for p in store.rglob("*") if p.is_file()) if stored else 0
        row["target_bytes"] = bench_growth.target_bytes(root)
        row["load"] = round(os.getloadavg()[0], 1)
        yield dict(shape=shape[0], crates=shape[1], mode=mode, scenario=scenario, round=index, **row)
    shutil.rmtree(root)


def main(*, pairs=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--shape", default="wide:50")
    parser.add_argument("--rounds", type=int, default=10)
    parser.add_argument("--compact", action="store_true")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error("expected a positive round count")
    shape, = bench_growth.shapes(args.shape)
    out = args.out.resolve()
    out.mkdir()
    bench_growth.generate(out / "snapshot", *shape)
    configs = {}
    prepared = []
    rows = []
    for mode, prefix in (("current", args.base), ("jit", args.prefix)):
        config = configure(out, mode, prefix, args.compact)
        prepared += bench_cold.prepare_sets(out, mode, config, bench_growth.SETS)
        bench_cold.write(out / "prepared.csv", prepared)
        configs[mode] = config
    indices = pairs(out, args.rounds) if pairs else range(1, args.rounds + 1)
    for index in indices:
        for mode in bench_cold.order(list(configs), index - 1):
            for row in measure(out, shape, configs[mode], mode, index):
                rows.append(row)
                bench_cold.write(out / "reuse.csv", rows)
                print(index, mode, row["scenario"], row["rustc"], round(row["total"], 3), flush=True)
    if pairs:
        rows = [row for row in rows if row["round"] in pairs.kept]
    summary = []
    for scenario in dict.fromkeys(r["scenario"] for r in rows):
        for mode in configs:
            group = [r for r in rows if r["scenario"] == scenario and r["mode"] == mode]
            for field in ("build", "launch", "total", "rustc", "hits", "target_bytes", "store_bytes"):
                values = [r[field] for r in group]
                summary.append(dict(scenario=scenario, mode=mode, metric=field, n=len(values),
                                    median=statistics.median(values), low=min(values), high=max(values)))
    bench_cold.write(out / "summary.csv", summary)


if __name__ == "__main__":
    main()
