"""Check reuse of verified MIR before and after real root and dependency edits in rust-analyzer."""
from functools import partial

import bench_mir_adapter as adapter
import bench_mir_native as native
import bench_mir_parser as parser
from mir_common import ROOT

MODES = ["stock", "cached", "mir"]
TIERED = ["stock", "tiered", "mir"]


def scenarios(root, package, *, edit_parser=False, transitive=None):
    edited_package = "stdx" if transitive else package
    yield from adapter.scenarios(root, edited_package, edit_parser=edit_parser)
    if edited_package == "stdx":
        # Appending the disjunct keeps native call counts and short-circuiting comparable.
        expr = "c.is_lowercase() || c.is_uppercase()"
        yield from adapter.edit(root / "crates/stdx/src/lib.rs", expr, expr + rf" || c == '\u{{{parser.NBSP:04X}}}'")


def sample(root, target, mode, scenario, index, package, *, transitive=None):
    cache = target.parent / f"{mode}-cache"
    extra = [f"--mir-cache={cache}"] if mode in parser.MIR_MODES else []
    if mode in parser.WARM_MODES:
        extra.append("--warm")
    if mode in parser.RECHECK_MODES:
        extra.append("--recheck")
    if mode in parser.DEP_MODES:
        extra.append("--recheck-deps")
    if mode in parser.TRANSITIVE_MODES:
        extra.append("--recheck-transitive=stdx")
    if mode == "shared":
        extra.append("--recheck-shared")
    run = parser.sample if package == "parser" else partial(adapter.sample, transitive=transitive)
    deleted = []
    if mode != "stock" and scenario == "deleted_private":
        deleted = sorted(cache.glob("*.zmd"))
    if mode != "stock" and scenario == "deleted_cargo":
        deleted = sorted(p for p in (target / "zrust-mir").rglob("libedition-*") if p.suffix in (".rlib", ".rmeta"))
    for path in deleted:
        path.unlink()
    row, answers = run(root, target, mode, scenario, index, package, extra=extra)
    if scenario in ("deleted_private", "deleted_cargo", "revert"):
        print("VERIFY", scenario, mode, "deleted", [p.name for p in deleted],
              {k: row.get(k) for k in ("cargo_runs", "cargo_unit_names", "mir_hit", "warm_hit", "cache_hit", "rechecked",
                                       "dep_analyses", "root_analyses", "positives")}, flush=True)
        return row, answers
    if package == "parser" and mode == "stock":
        adapter.check_edit(target, package, scenario, answers)
    if mode in ("cached", "tiered") and (row["export_ns"] == 0 or row.get("mir_hit") or row.get("mir_stored")):
        raise RuntimeError(f"baseline runner must export fresh MIR: {row}")
    if mode in parser.MIR_MODES:
        hit = scenario in ("prepared", "edit_hit")
        if (row["mir_hit"] != hit or row["mir_stored"] != (not hit) or row["root_analyses"] != int(not hit) or
                (row["export_ns"] == 0) != hit or (hit and row["mir_store_ns"])):
            raise RuntimeError(f"wrong MIR path for {package} {scenario}: {row}")
        edited = scenario in ("edit", "edit_hit")
        expected = {1, 2} if edited else {1}
        # The previous mode must fall back to Cargo on the larger graph.
        depth = int(mode == "deps")
        if transitive:
            depth = len(transitive.dependencies) if mode == transitive.direct_mode else 0
        if mode in parser.DEP_MODES:
            row["dep_entries"], row["dep_bytes"] = adapter.entry_stats(cache, "zmd", {depth if edited else 0})
            if edited:
                expected = {2}
        row["mir_entries"], row["mir_bytes"] = adapter.entry_stats(cache, "zmc", expected)
        if mode in parser.WARM_MODES:
            dependency = depth if scenario == "edit" else 0
            direct = dependency > 0 or (mode == "recheck" and scenario == "edit" and package != native.PROBE)
            for count, duration, required in (("rechecked", "recheck_ns", direct),
                                              ("dep_analyses", "dep_recheck_ns", dependency)):
                elapsed = row.get(duration, 0)
                if row.get(count, 0) != required or (elapsed <= 0 if required else elapsed != 0):
                    raise RuntimeError(f"wrong {count} for {package} {scenario}: {row}")
            if mode in parser.TRANSITIVE_MODES:
                stages = [row["transitive_recheck_ns"]]
                if transitive.shared:
                    stages.append(row["consumer_recheck_ns"])
                # The remaining interval includes the final parser compilation.
                valid = min(stages) > 0 and sum(stages) < row["dep_recheck_ns"] if dependency else not any(stages)
                if not valid:
                    raise RuntimeError(f"wrong transitive timing for {scenario}: {row}")
            if (row["warm_hit"] != hit or row["warm_stored"] != (not hit) or
                    row["cargo_runs"] != int(not (hit or direct)) or (hit and row["warm_store_ns"])):
                raise RuntimeError(f"wrong warm path for {package} {scenario}: {row}")
            row["warm_entries"], row["warm_bytes"] = adapter.entry_stats(cache, "zmw", {1})
    return row, answers


def benchmark(description, modes, parser_modes=(), *, native_packages=tuple(native.CALLS), prepare=native.prepare,
              transitive=None, argv=None):

    def triple(root, scratch, scenario, index, idle_wait, package):
        if package == "parser":
            return parser.group(root, scratch, scenario, index, idle_wait, package, parser_modes, sample)
        return adapter.triple(root, scratch, scenario, index, idle_wait, package, modes=modes,
                              run=partial(sample, transitive=transitive))

    edits = {"stdx": "add U+00A0 to char_has_case", native.PROBE: "add U+00A0 to parser whitespace"}
    if transitive:
        edits[native.PROBE] = f"add U+00A0 to stdx::char_has_case with {transitive.description}"
    if "recheck" in parser_modes:
        edits["parser"] = "add U+00A0 to the local is_whitespace leaf"
    calls = {p: native.CALLS[p] for p in native_packages}
    packages = list(calls)
    if parser_modes:
        packages.append("parser")
    tiered = dict(parser_modes=parser_modes, threshold=parser.THRESHOLD) if parser_modes else {}
    parser.benchmark(description, 9, packages, triple,
                     argv=argv, prepare=prepare, fixtures=(native.KEEP, ROOT / "shim/src/mir_adapter.rs"),
                     scenarios=partial(scenarios, edit_parser="parser" in edits, transitive=transitive),
                     native=calls, modes=modes, **tiered, cached_cargo_fingerprint="content",
                     edit={p: edits[p] for p in packages if p in edits})


if __name__ == "__main__":
    benchmark(__doc__, MODES, TIERED)
