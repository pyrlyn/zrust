"""Check reuse of verified MIR before and after real root and dependency edits in rust-analyzer."""
from functools import partial

import bench_mir_adapter as adapter
import bench_mir_native as native
import bench_mir_parser as parser
from mir_common import ROOT

MODES = ["stock", "cached", "mir"]
TIERED = ["stock", "tiered", "mir"]


def scenarios(root, package, *, edit_parser=False):
    yield from adapter.scenarios(root, package, edit_parser=edit_parser)
    if package == "stdx":
        # Appending the disjunct keeps native call counts and short-circuiting comparable.
        expr = "c.is_lowercase() || c.is_uppercase()"
        yield from adapter.edit(root / "crates/stdx/src/lib.rs", expr, expr + rf" || c == '\u{{{parser.NBSP:04X}}}'")


def sample(root, target, mode, scenario, index, package):
    cache = target.parent / f"{mode}-cache"
    extra = [f"--mir-cache={cache}"] if mode in parser.MIR_MODES else []
    if mode in parser.WARM_MODES:
        extra.append("--warm")
    if mode in parser.RECHECK_MODES:
        extra.append("--recheck")
    if mode == "deps":
        extra.append("--recheck-deps")
    run = parser.sample if package == "parser" else adapter.sample
    row, answers = run(root, target, mode, scenario, index, package, extra=extra)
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
        if mode == "deps":
            # Only the edit produces a private archive and metadata pair.
            row["dep_entries"], row["dep_bytes"] = adapter.entry_stats(cache, "zmd", {int(edited)})
            if edited:
                expected = {2}
        row["mir_entries"], row["mir_bytes"] = adapter.entry_stats(cache, "zmc", expected)
        if mode in parser.WARM_MODES:
            dependency = mode == "deps" and scenario == "edit"
            direct = dependency or (mode == "recheck" and scenario == "edit" and package != native.PROBE)
            for count, duration, required in (("rechecked", "recheck_ns", direct),
                                              ("dep_analyses", "dep_recheck_ns", dependency)):
                elapsed = row.get(duration, 0)
                if row.get(count, 0) != required or (elapsed <= 0 if required else elapsed != 0):
                    raise RuntimeError(f"wrong {count} for {package} {scenario}: {row}")
            if (row["warm_hit"] != hit or row["warm_stored"] != (not hit) or
                    row["cargo_runs"] != int(not (hit or direct)) or (hit and row["warm_store_ns"])):
                raise RuntimeError(f"wrong warm path for {package} {scenario}: {row}")
            row["warm_entries"], row["warm_bytes"] = adapter.entry_stats(cache, "zmw", {1})
    return row, answers


def benchmark(description, modes, parser_modes=(), *, native_packages=tuple(native.CALLS)):
    def triple(root, scratch, scenario, index, idle_wait, package):
        if package == "parser":
            return parser.group(root, scratch, scenario, index, idle_wait, package, parser_modes, sample)
        return adapter.triple(root, scratch, scenario, index, idle_wait, package, modes=modes, run=sample)

    edits = {"stdx": "add U+00A0 to char_has_case", native.PROBE: "add U+00A0 to parser whitespace"}
    if "recheck" in parser_modes:
        edits["parser"] = "add U+00A0 to the local is_whitespace leaf"
    calls = {p: native.CALLS[p] for p in native_packages}
    packages = list(calls)
    if parser_modes:
        packages.append("parser")
    tiered = dict(parser_modes=parser_modes, threshold=parser.THRESHOLD) if parser_modes else {}
    parser.benchmark(description, 9, packages, triple,
                     prepare=native.prepare, fixtures=(native.KEEP, ROOT / "shim/src/mir_adapter.rs"),
                     scenarios=partial(scenarios, edit_parser="parser" in edits),
                     native=calls, modes=modes, **tiered, cached_cargo_fingerprint="content",
                     edit={p: edits[p] for p in packages if p in edits})


if __name__ == "__main__":
    benchmark(__doc__, MODES, TIERED)
