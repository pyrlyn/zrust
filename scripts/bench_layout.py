"""Compare main, existing reuse and a candidate on the T58 graphs."""
import argparse
import itertools
from pathlib import Path
import re
import shutil
import statistics
import subprocess

import backend_audit
import bench_cold
import bench_growth
import bench_lsp
import bench_quiet

ARMS = ("main", "reuse", "adaptive")
SCENARIOS = ("sources", "noop", "large-body", "large-api", "middle-body", "middle-api",
             "leaf-body", "leaf-api", "stored-large-body", "stored-leaf-body", "stored-leaf-api")


def orders(arms):
    # Consecutive triples reverse order, and each arm occupies each position twice.
    return tuple(order for i in range(3) for rotation in [bench_cold.order(arms, i)]
                 for order in (rotation, rotation[::-1]))


class Graph:
    def __init__(self, shape, modules):
        self.shape = shape
        self.uses = bench_growth.dependencies(*shape)
        self.modules = modules
        self.indices = {"leaf": 0, "middle": len(self.uses) // 2, "large": len(self.uses) - 1}
        self.reset()

    def reset(self):
        self.salts = {}
        self.bias = {i: 1000 for i in self.indices.values()}

    def source(self, i):
        # Edit only the last module to preserve source positions in the rest of the library.
        nested = ""
        extra = ".wrapping_add(BIAS)"
        if i == self.indices["large"]:
            for n in range(self.modules):
                j = len(self.uses) + n
                body = bench_growth.library(j, [], self.salts.get(j, 1000))
                nested += f"pub mod part{n} {{\n{body}}}\n"
                extra += f".wrapping_add(part{n}::run(x))"
        return (f"pub const BIAS: u64 = {self.bias[i]};\n"
                + bench_growth.library(i, self.uses[i], self.salts.get(i, 1000), extra=extra) + nested)

    def generate(self, root):
        bench_growth.generate(root, *self.shape)
        for i in self.indices.values():
            (root / f"c{i}/src/lib.rs").write_text(self.source(i))

    def answer(self):
        # Each independent nested run contributes exactly one more library with no edges.
        plain = bench_growth.answer(self.uses + [[]] * self.modules, 1000, "m0", overrides=self.salts)
        return f"m0 {int(plain.split()[1]) + sum(self.bias.values())}\n"

    def edit(self, scenario, attempt):
        if scenario == "sources" or scenario.startswith("stored-"):
            self.reset()
        if scenario in ("sources", "noop"):
            return 0, None
        where, kind = scenario.removeprefix("stored-").split("-")
        i = self.indices[where]
        value = 1000 + attempt
        if value > 9999:
            raise ValueError("edit changed width")
        if kind == "body":
            index = len(self.uses) + self.modules - 1 if where == "large" else i
            self.salts[index] = value
        else:
            self.bias[i] = value
        return i, self.source(i)

    def check(self, scenario, arm, edited, runs, hits):
        if scenario == "noop":
            expected = set()
        elif scenario == "sources":
            expected = set(range(len(self.uses)))
        else:
            expected = {edited}
            for i, deps in enumerate(self.uses):
                if expected.intersection(deps):
                    expected.add(i)
        live = {f"c{i}" for i in expected}
        if live:
            live.add("app")
        scheduled = len(live)
        if arm != "main" and scenario.endswith("-body"):
            # T55 also restores transitive dependents and the launcher. Sets omit the app.
            live = {f"c{edited}"}
            if scenario.startswith("stored-"):
                live.add("app")
        if len(runs) != len(live) or set(runs) != live or hits != scheduled - len(live):
            raise RuntimeError(f"{scenario} {arm} unexpected compiles {live ^ set(runs)}, hits {hits}")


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
    return data[24:40].hex()


def configure(out, mode, prefix, adaptive):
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
    if adaptive:
        env["ZRUST_REUSE_COMPACT"] = "adaptive"
    return config


def checked_build(out, root, config, log, expected, scenario, crates, edited):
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
    elif not audit or edited not in runs:
        raise RuntimeError(f"missing audit, edited crate compilation: {log}")
    row["hits"] = row["rustc"] - len(runs)
    # Cargo may replay an earlier "hit" even on a no-op. Only the shim can append
    # to the private live log, including for crates whose CGUs were all reusable.
    row["cargo_units"] = row.pop("rustc")
    row["rustc"] = len(runs)
    row["answer"] = expected.strip()
    totals = backend_audit.summarize(audit)["totals"]
    row.update(totals)
    return row, runs


def objects(root, index):
    # The suffix of an object path can change on a hit. Count a retained hard link only once.
    pattern = f"zrust-*/aarch*/debug/build/c{index}/*/out/*.rcgu.o"
    return {(st.st_dev, st.st_ino, st.st_mtime_ns): st.st_size
            for path in (root / "target").glob(pattern) if (st := path.stat())}


def sample(place, mode, config, graph, arm, scenario, attempt, edited, source):
    stored = scenario.startswith("stored-")
    root = place / mode
    if stored or scenario == "sources":
        root = bench_cold.checkout(place, mode)
    if stored:
        cmd, env, binary = config
        config = cmd, env | {"ZRUST_CARGO_SETS": str(place / f"{mode}-sets-crates")}, binary
    before = objects(root, edited) if source is not None and not stored else {}
    if source is not None:
        (root / f"c{edited}/src/lib.rs").write_text(source)
    log = place / f"{scenario}-{attempt}.log"
    row, runs = checked_build(place, root, config, log, graph.answer(), scenario,
                              len(graph.uses), f"c{edited}")
    graph.check(scenario, arm, edited, runs, row["hits"])
    if scenario == "sources" and (row["success"] != len(runs) or row["native"] != row["regular"]):
        raise RuntimeError(f"incomplete cold audit in {log}")
    # Cargo reprints old diagnostics, so use only the shim's live log to count work on this edit.
    units = {int(i): (int(count), int(hits)) for i, hits, count in
             re.findall(r"^zrust: c(\d+): reused (\d+) of (\d+) codegen units", (place / "live").read_text(), re.M)}
    expected_compact = {i for i, deps in enumerate(graph.uses)
                        if arm == "adaptive" and deps and i != graph.indices["large"] and f"c{i}" in runs}
    compact = {i for i, (count, _) in units.items() if count == 4}
    if compact != expected_compact or len(units) != len(runs) - ("app" in runs):
        raise RuntimeError(f"unexpected compact libraries in {log}: {compact ^ expected_compact}")
    row["compact_libs"] = len(compact)
    for name, i in graph.indices.items():
        count, hits = units.get(i, (0, 0))
        row[name + "_units"] = count
        row[name + "_rebuilt"] = count - hits
        if f"c{i}" in runs and (not count or (name in ("large", "leaf") and count <= 4)):
            raise RuntimeError(f"unexpected {name} layout in {log}")
    current = objects(root, edited) if before else {}
    replaced = current.keys() - before.keys()
    row["new_objects"] = len(replaced)
    row["new_object_bytes"] = sum(current[key] for key in replaced)
    if source is not None and not stored and not replaced:
        raise RuntimeError(f"missing edited object in {log}")
    return row


def summarize(rows, arms=ARMS):
    summary = []
    for scenario in SCENARIOS:
        group = [r for r in rows if r["scenario"] == scenario and r["kept"]]
        for metric in ("build", "launch", "total", "rustc", "hits", "target_bytes", "new_object_bytes"):
            values = [[r[metric] for r in group if r["arm"] == a] for a in arms]
            for a, b in itertools.combinations(range(3), 2):
                diff = [y - x for x, y in zip(values[a], values[b], strict=True)]
                summary.append(dict(scenario=scenario, metric=metric, baseline=arms[a], candidate=arms[b],
                                    n=len(diff), before=statistics.median(values[a]), after=statistics.median(values[b]),
                                    before_min=min(values[a]), before_max=max(values[a]),
                                    after_min=min(values[b]), after_max=max(values[b]),
                                    median=statistics.median(diff), low=min(diff), high=max(diff),
                                    lower=sum(d < 0 for d in diff)))
    return summary


def compare(args):
    shape, = bench_growth.shapes(args.shape)
    if shape[1] < 4 or args.modules < 1 or args.rounds < 1:
        raise ValueError("need at least four crates, one extra module and one round")
    graph = Graph(shape, args.modules)
    out = args.out.resolve()
    out.mkdir()
    configs = {}
    arms = ("main", "reuse", args.candidate)
    permutations = orders(arms)
    for arm in arms:
        place = out / arm
        mode = "current" if arm == "main" else "jit"
        graph.generate(place / "snapshot")
        prefix = {"main": args.base, "reuse": args.reuse, args.candidate: args.prefix}[arm]
        config = configure(place, mode, prefix, arm == "adaptive")
        configs[arm] = place, mode, config

    rows = []
    for scenario in SCENARIOS:
        print(scenario, flush=True)
        if scenario == "stored-large-body":
            prepared = []
            for arm, (place, mode, config) in configs.items():
                if args.monitor:
                    bench_quiet.wait_for_quiet()
                prepared.extend(dict(arm=arm, **r) for r in bench_cold.prepare_sets(place, mode, config, bench_growth.SETS))
            bench_cold.write(out / "prepared.csv", prepared)
        folder = out / scenario
        folder.mkdir()
        kept = set()
        trials = bench_quiet.triples(folder, args.rounds, kept) if args.monitor else range(1, args.rounds + 1)
        for attempt in trials:
            # Rejections must not change the next permutation. They do consume a distinct literal.
            rank = len(kept) if args.monitor else attempt - 1
            edited, source = graph.edit(scenario, attempt)
            for position, arm in enumerate(permutations[rank % len(permutations)]):
                row = sample(*configs[arm], graph, arm, scenario, attempt, edited, source)
                rows.append(dict(shape=args.shape, modules=args.modules, scenario=scenario, attempt=attempt,
                                 position=position, arm=arm, kept=0, target_bytes=0, **row))
                print(attempt, arm, row["rustc"], row["hits"], round(row["total"], 3), flush=True)
            for row in rows[-3:]:
                place, mode, _ = configs[row["arm"]]
                root = place / mode
                target, = (root / "target").glob("zrust-*")
                for name, i in graph.indices.items():
                    row[name + "_hash"] = metadata(target, f"c{i}")
                row["target_bytes"] = bench_growth.target_bytes(root)
            bench_cold.write(out / "trials.csv", rows)
        for row in rows:
            if row["scenario"] == scenario:
                row["kept"] = int(not args.monitor or row["attempt"] in kept)
        bench_cold.write(out / "trials.csv", rows)
    bench_cold.write(out / "summary.csv", summarize(rows, arms))
    for place, mode, _ in configs.values():
        shutil.rmtree(place / mode)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--reuse", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--candidate", choices=("adaptive", "fixed"), default="adaptive",
                        help="use the opt-in compact layout or test a fixed driver with its defaults")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--shape", required=True)
    parser.add_argument("--rounds", type=int, default=6)
    parser.add_argument("--modules", type=int, default=32)
    parser.add_argument("--monitor", action="store_true", help="wait for quiet and reject interrupted triples")
    args = parser.parse_args()
    if args.monitor:
        import fcntl
        with open(bench_quiet.__file__) as gate:
            fcntl.flock(gate, fcntl.LOCK_EX)
            bench_quiet.wait_for_quiet()
            compare(args)
    else:
        compare(args)
