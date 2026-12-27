"""Alternate T55 builds on one generated workspace at a time. Count rustc behind zrust-rustc."""
import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess

import backend_audit
import bench_cold
import bench_growth
import bench_lsp


def counter(out, compiler):
    wrapper = out / "count-rustc"
    log = out / "live"
    wrapper.write_text(f"""#!/bin/sh
if [ "$2" = "--crate-name" ]; then echo "$3" >> {shlex.quote(str(log))}; fi
exec {shlex.quote(compiler)} "$@"
""")
    wrapper.chmod(0o755)
    return wrapper


def measure(out, shape, config, mode, index):
    command, env, binary = config
    uses = bench_growth.dependencies(*shape)
    for scenario in ("sources", "body", "line", "api", "stored-body", "stored-api"):
        stored = scenario.startswith("stored-")
        if stored or scenario == "sources":
            root = bench_cold.checkout(out, mode)
        salt = 1000
        if scenario != "sources":
            api = scenario.endswith("api")
            salt += index * 3 + int(api) + 2 * (scenario == "line")
            # T71: a body edit that adds a line moves every item below it.
            source = bench_growth.library(0, [], salt, line=scenario == "line")
            if api:
                source = f"pub const SALT: u64 = {salt};\n" + source.replace(f"^ {salt}", "^ SALT")
            (root / "c0/src/lib.rs").write_text(source)
        expected = bench_growth.answer(uses, salt, "m0")
        store = out / f"{mode}-sets-crates"
        active = env | {"ZRUST_CARGO_SETS": str(store)} if stored else env
        log = out / f"{mode}-{index}-{scenario}"
        live = out / "live"
        live.write_text("")
        row = bench_growth.build(root, (command, active, binary), log, expected)
        if stored != (row["install"] is not None):
            raise RuntimeError(f"unexpected prepared set state: {log}")
        runs = live.read_text().splitlines()
        audit = backend_audit.read(log.read_text().splitlines())
        if not audit or "c0" not in runs:
            raise RuntimeError(f"no audit or bottom compilation: {log}")
        row["cargo_units"] = row.pop("rustc")
        row["rustc"] = len(runs)
        row["answer"] = expected.strip()
        row["store_bytes"] = sum(p.stat().st_size for p in store.rglob("*") if p.is_file()) if stored else 0
        row["target_bytes"] = bench_growth.target_bytes(root)
        row["load"] = round(os.getloadavg()[0], 1)
        totals = backend_audit.summarize(audit)["totals"]
        row.update({name: total for name, total in totals.items() if name.startswith("llvm_")})
        yield dict(shape=shape[0], crates=shape[1], mode=mode, scenario=scenario, round=index, **row)
    shutil.rmtree(root)


def analyzer(out, args):
    """Use the same editor and revision as the cold benchmark, recording only calls past the driver."""
    bench_lsp.prepare(out, args.checkout, args.prefix, args.base)
    configs, sizes, rows = {}, {}, []
    for mode in ("current", "jit"):
        config = bench_lsp.config(out, mode, native=True)
        env = config[1]
        del env["RUSTC_WRAPPER"]
        wrapper = out / f"{mode}-rustc"
        compiler = shlex.quote(env["ZRUST_RUSTC"])
        wrapper.write_text(bench_lsp.WRAPPER.replace("suffix=", f'set -- {compiler} "$@"\nsuffix=', 1))
        wrapper.chmod(0o700)
        env["ZRUST_RUSTC"] = str(wrapper)
        prepared, = bench_cold.prepare_sets(out, mode, config, bench_growth.SETS)
        sizes[mode] = prepared["bytes"]
        configs[mode] = config
    for index in range(1, args.rounds + 1):
        for mode in bench_cold.order(list(configs), index - 1):
            for scenario in ("sources", "hir-ty", "hir-ty-api"):
                row, root, _ = bench_cold.sample(out, mode, scenario, index, configs[mode])
                row["store_bytes"] = 0 if scenario == "sources" else sizes[mode]
                row["target_bytes"] = bench_growth.target_bytes(root)
                rows.append(row)
                bench_cold.write(out / "reuse.csv", rows)
                shutil.rmtree(root)
                print(index, mode, scenario, row["rustc"], round(row["total"], 3), flush=True)
    bench_cold.write(out / "summary.csv", bench_cold.summarize(rows))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--out", type=Path, required=True)
    project = parser.add_mutually_exclusive_group()
    project.add_argument("--shape", default="wide:50")
    project.add_argument("--checkout", type=Path, help="pinned rust-analyzer checkout")
    parser.add_argument("--rounds", type=int, default=10)
    args = parser.parse_args()
    shape, = bench_growth.shapes(args.shape)
    out = args.out.resolve()
    out.mkdir()
    if args.checkout:
        return analyzer(out, args)
    bench_growth.generate(out / "snapshot", *shape)
    configs = {}
    rows = []
    for mode, directory, prefix in (("current", "base", args.base), ("jit", "native", args.prefix)):
        bench_lsp.install(out / directory, prefix)
        config = bench_lsp.config(out, mode, native=True, package="app", binary="app")
        env = config[1]
        del env["RUSTC_WRAPPER"]
        if not configs:
            compiler = env["ZRUST_RUSTC"]
            subprocess.run([Path(compiler).with_name("cargo"), "generate-lockfile", "--offline"],
                           cwd=out / "snapshot", env=env, check=True)
            wrapper = counter(out, compiler)
        env.update(ZRUST_RUSTC=str(wrapper), ZRUST_REUSE_VERBOSE="1")
        bench_cold.prepare_sets(out, mode, config, bench_growth.SETS)
        configs[mode] = config
    for index in range(1, args.rounds + 1):
        for mode in bench_cold.order(list(configs), index - 1):
            for row in measure(out, shape, configs[mode], mode, index):
                rows.append(row)
                bench_cold.write(out / "reuse.csv", rows)
                print(index, mode, row["scenario"], row["rustc"], round(row["total"], 3), flush=True)
    bench_cold.write(out / "summary.csv", bench_growth.summarize(rows))


if __name__ == "__main__":
    main()
