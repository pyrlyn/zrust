"""Compare the incremental cost of four CGUs inside a dependent with a large number of modules."""
import argparse
import itertools
from pathlib import Path
import re
import shutil
import statistics

import bench_body
import bench_cold
import bench_growth

ARMS = ("main", "reuse", "compact")
# Consecutive triples reverse order, and each arm occupies each position twice.
ORDERS = tuple(order for i in range(3) for rotation in [bench_cold.order(ARMS, i)]
               for order in (rotation, rotation[::-1]))
SCENARIOS = ("sources", "noop", "large-body", "large-api", "middle-body", "middle-api",
             "leaf-body", "leaf-api", "stored-large-body", "stored-leaf-body")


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
        # Inline modules keep the dependent eligible for the single-source proof. Change only
        # the last module to keep source positions stable in all the other modules.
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
        # Only a direct consumer of leaves can present the full proof.
        restored = set()
        if arm != "main" and scenario.endswith("leaf-body"):
            restored = {i for i in expected if 0 in self.uses[i]}
        live = {f"c{i}" for i in expected - restored}
        if live:
            live.add("app")
        if len(runs) != len(live) or set(runs) != live or hits != len(restored):
            raise RuntimeError(f"{scenario} {arm} unexpected compiles {live ^ set(runs)}, hits {hits}")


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
    row, runs = bench_body.checked_build(place, root, config, log, graph.answer(), scenario,
                                         len(graph.uses), f"c{edited}")
    graph.check(scenario, arm, edited, runs, row["hits"])
    if scenario == "sources" and (row["success"] != len(runs) or row["native"] != row["regular"]):
        raise RuntimeError(f"incomplete cold audit in {log}")
    # Cargo reprints old diagnostics, so use only the shim's live log to count work on this edit.
    units = {int(i): (int(count), int(hits)) for i, hits, count in
             re.findall(r"^zrust: c(\d+): reused (\d+) of (\d+) codegen units", (place / "live").read_text(), re.M)}
    for name, i in graph.indices.items():
        count, hits = units.get(i, (0, 0))
        row[name + "_units"] = count
        row[name + "_rebuilt"] = count - hits
        if f"c{i}" in runs and (not count or (arm == "compact" and i and count > 4)):
            raise RuntimeError(f"unexpected {name} layout in {log}")
    current = objects(root, edited) if before else {}
    replaced = current.keys() - before.keys()
    row["new_objects"] = len(replaced)
    row["new_object_bytes"] = sum(current[key] for key in replaced)
    if source is not None and not stored and not replaced:
        raise RuntimeError(f"missing edited object in {log}")
    return row


def summarize(rows):
    summary = []
    for scenario in SCENARIOS:
        group = [r for r in rows if r["scenario"] == scenario and r["kept"]]
        for metric in ("build", "launch", "total", "rustc", "hits", "target_bytes", "new_object_bytes"):
            values = [[r[metric] for r in group if r["arm"] == a] for a in ARMS]
            for a, b in itertools.combinations(range(3), 2):
                diff = [y - x for x, y in zip(values[a], values[b], strict=True)]
                summary.append(dict(scenario=scenario, metric=metric, baseline=ARMS[a], candidate=ARMS[b],
                                    n=len(diff), before=statistics.median(values[a]), after=statistics.median(values[b]),
                                    median=statistics.median(diff), low=min(diff), high=max(diff),
                                    lower=sum(d < 0 for d in diff)))
    return summary


def compare(args, pairs=None):
    shape, = bench_growth.shapes(args.shape)
    if shape[1] < 4 or args.modules < 1 or args.rounds < 1:
        raise ValueError("need at least four crates, one extra module and one round")
    graph = Graph(shape, args.modules)
    out = args.out.resolve()
    out.mkdir()
    configs = {}
    for arm in ARMS:
        place = out / arm
        mode = "current" if arm == "main" else "jit"
        graph.generate(place / "snapshot")
        config = bench_body.configure(place, mode, args.base if arm == "main" else args.prefix, arm == "compact")
        configs[arm] = place, mode, config

    rows = []
    for scenario in SCENARIOS:
        print(scenario, flush=True)
        if scenario == "stored-large-body":
            prepared = []
            for arm, (place, mode, config) in configs.items():
                prepared.extend(dict(arm=arm, **r) for r in bench_cold.prepare_sets(place, mode, config, bench_growth.SETS))
            bench_cold.write(out / "prepared.csv", prepared)
        folder = out / scenario
        folder.mkdir()
        if pairs:
            pairs.kept = set()
        trials = pairs(folder, args.rounds) if pairs else range(1, args.rounds + 1)
        for attempt in trials:
            # Rejections must not change the next permutation. They do consume a distinct literal.
            rank = len(pairs.kept) if pairs else attempt - 1
            edited, source = graph.edit(scenario, attempt)
            for position, arm in enumerate(ORDERS[rank % len(ORDERS)]):
                row = sample(*configs[arm], graph, arm, scenario, attempt, edited, source)
                rows.append(dict(shape=args.shape, modules=args.modules, scenario=scenario, attempt=attempt,
                                 position=position, arm=arm, kept=0, target_bytes=0, **row))
                print(attempt, arm, row["rustc"], row["hits"], round(row["total"], 3), flush=True)
            for row in rows[-3:]:
                place, mode, _ = configs[row["arm"]]
                root = place / mode
                target, = (root / "target").glob("zrust-*")
                for name, i in graph.indices.items():
                    row[name + "_hash"] = bench_body.metadata(target, f"c{i}")[0].hex()
                row["target_bytes"] = bench_growth.target_bytes(root)
            bench_cold.write(out / "trials.csv", rows)
        for row in rows:
            if row["scenario"] == scenario:
                row["kept"] = int(not pairs or row["attempt"] in pairs.kept)
        bench_cold.write(out / "trials.csv", rows)
    bench_cold.write(out / "summary.csv", summarize(rows))
    for place, mode, _ in configs.values():
        shutil.rmtree(place / mode)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--shape", required=True)
    parser.add_argument("--rounds", type=int, default=6)
    parser.add_argument("--modules", type=int, default=32)
    parser.add_argument("--monitor", action="store_true", help="use bench_quiet from the T57 checkout on PYTHONPATH")
    args = parser.parse_args()
    if args.monitor:
        import bench_quiet
        import fcntl
        with open(bench_quiet.__file__) as gate:
            fcntl.flock(gate, fcntl.LOCK_EX)
            bench_quiet.wait_for_quiet()
            compare(args, bench_quiet.pairs)
    else:
        compare(args)
