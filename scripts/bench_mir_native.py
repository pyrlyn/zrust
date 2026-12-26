"""Check two native dependency boundaries over all Unicode scalars in a pinned rust-analyzer workspace."""
import subprocess
import tomllib

import backend_audit
from bench_mir_parser import CARGO, INPUTS, benchmark, cargo_env, group, measure
from mir_common import FIXTURES, TARGET, events

PROBE = "t63-probe"
KEEP = FIXTURES / "keep.rs"
CALLS = {
    "stdx": ("stdx::char_has_case", "core-char"),
    PROBE: ("t63_probe::keep", "parser::is_rust_whitespace"),
}


def add_member(root, name, dependency, source):
    # Cargo discovers test crates through the existing crates/* glob in the private git archive.
    member = root / "crates" / name
    (member / "src").mkdir(parents=True)
    (member / "src/lib.rs").write_bytes(source)
    (member / "Cargo.toml").write_text(
        f'[package]\nname = "{name}"\nversion = "0.0.0"\nedition.workspace = true\n'
        f'[dependencies]\n{dependency} = {{ path = "../{dependency}" }}\n')


def prepare(root, *, shared=False):
    add_member(root, PROBE, "parser", KEEP.read_bytes())
    lock = root / "Cargo.lock"
    before = tomllib.loads(lock.read_text())
    subprocess.run([CARGO, "tree", "--offline", "--target=" + TARGET, "-p", PROBE], cwd=root,
                   env=cargo_env(), check=True, stdout=subprocess.DEVNULL)
    after = tomllib.loads(lock.read_text())
    after["package"].remove(dict(name=PROBE, version="0.0.0", dependencies=["parser"]))
    if shared:
        after["package"].remove(dict(name="bridge", version="0.0.0", dependencies=["stdx"]))
        parser, = [p for p in after["package"] if p["name"] == "parser"]
        parser["dependencies"].remove("bridge")
    if after != before:
        raise RuntimeError("adding the test caller changed the pinned dependency graph")


def metrics(package, log):
    trace = events(log)
    e = dict(trace)
    stamps = [data["ns"] for _, data in trace]
    slots = [0] if package == PROBE else [1, 2]
    expected = (["frontend_done", "prepared", "native_bound", "first_step"] +
                ["dependency_return"] * len(slots) + ["first_result", "result"])
    if ([name for name, _ in trace] != expected or stamps != sorted(stamps) or
            backend_audit.read(log.splitlines())):
        raise RuntimeError(f"unexpected native execution\n{log}")
    returns = [(d["slot"], d["arg"], d["value"]) for name, d in trace if name == "dependency_return"]
    bound, first, result = e["native_bound"], e["first_result"], e["result"]
    if (e["prepared"]["functions"] != 1 or bound["imports"] != len(slots) or
            returns != [(slot, 0, 0) for slot in slots] or first["arg"] or first["value"] != (package == PROBE) or
            result["inputs"] != INPUTS or result["status"] or result["native_calls"]):
        raise RuntimeError(f"unexpected native calls\n{log}")
    counts = {k: result[k] for k in ("dependency_calls", "parser_calls", "lower_calls", "upper_calls", "native_calls")}
    row = dict(frontend_done_ns=e["frontend_done"]["ns"], export_ns=e["frontend_done"]["export_ns"],
               decode_ns=e["prepared"]["ns"] - e["frontend_done"]["ns"], bind_ns=bound["bind_ns"],
               first_step_ns=e["first_step"]["ns"], vm_first_result_ns=first["ns"],
               remaining_ns=result["ns"] - first["ns"], runner_rss=result["runner_rss"],
               children_rss=result["children_rss"], **counts)
    if "cache_hit" in bound:
        row.update(adapter_build_ns=bound["build_ns"], cache_hit=bound["cache_hit"], cache_stored=bound["cache_stored"],
                   cache_lookup_ns=bound["cache_lookup_ns"], cache_store_ns=bound["cache_store_ns"])
    return row


def sample(root, target, mode, scenario, index, package, *, extra=(), edited=False, transitive=None):
    path, native = CALLS[package]
    flags = ["--no-jit", f"--root={path}", f"--native={native}", *extra]
    row, answers, log = measure(root, target, mode, scenario, index, package, flags, transitive=transitive)
    # The pinned stdx predicate excludes another 4,766 cased scalars in this fixture.
    extra_cased = 4_766 if transitive and not transitive.upstream else 0
    if package == PROBE and row["positives"] != INPUTS - 11 - extra_cased - int(edited):
        raise RuntimeError("unexpected number of scalars accepted by the probe")
    if mode != "stock":
        row.update(metrics(package, log))
    return row, answers


def compare(root, scratch, scenario, index, idle_wait, package, modes=("stock", "native"), run=sample):
    rows = group(root, scratch, scenario, index, idle_wait, package, modes, run)
    if package == PROBE:
        expected = (INPUTS, 0, 0)
    else:
        # Independently count when || must skip the second call, outside both measured commands.
        lower = int(subprocess.check_output([scratch / "stock/oracle", "--lower-count"]))
        expected = (0, INPUTS, INPUTS - lower)
    for row in rows:
        if row["mode"] == "stock":
            continue
        if package != PROBE:
            row["stock_lowercase"] = lower
        got = tuple(row[key] for key in ("parser_calls", "lower_calls", "upper_calls"))
        if got != expected or row["dependency_calls"] != sum(expected):
            raise RuntimeError(f"expected native counts {expected}, got {row}")
    return rows


def main():
    benchmark(__doc__, 8, list(CALLS), compare, prepare=prepare, fixtures=(KEEP,), native=CALLS)


if __name__ == "__main__":
    main()
