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


def prepare(root):
    # Cargo discovers the probe through the existing crates/* glob in the private git archive.
    member = root / "crates" / PROBE
    (member / "src").mkdir(parents=True)
    (member / "src/lib.rs").write_bytes(KEEP.read_bytes())
    (member / "Cargo.toml").write_text(
        f'[package]\nname = "{PROBE}"\nversion = "0.0.0"\nedition.workspace = true\n'
        '[dependencies]\nparser = { path = "../parser" }\n')
    lock = root / "Cargo.lock"
    before = tomllib.loads(lock.read_text())
    subprocess.run([CARGO, "tree", "--offline", "--target=" + TARGET, "-p", PROBE], cwd=root,
                   env=cargo_env(), check=True, stdout=subprocess.DEVNULL)
    after = tomllib.loads(lock.read_text())
    after["package"].remove(dict(name=PROBE, version="0.0.0", dependencies=["parser"]))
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
    return dict(frontend_done_ns=e["frontend_done"]["ns"], export_ns=e["frontend_done"]["export_ns"],
                decode_ns=e["prepared"]["ns"] - e["frontend_done"]["ns"], bind_ns=bound["bind_ns"],
                first_step_ns=e["first_step"]["ns"], vm_first_result_ns=first["ns"],
                remaining_ns=result["ns"] - first["ns"], runner_rss=result["runner_rss"],
                children_rss=result["children_rss"], **counts)


def sample(root, target, mode, scenario, index, package):
    path, native = CALLS[package]
    flags = ["--no-jit", f"--root={path}", f"--native={native}"]
    row, answers, log = measure(root, target, mode, scenario, index, package, flags)
    if package == PROBE and row["positives"] != INPUTS - 11:
        raise RuntimeError("unexpected number of non-whitespace scalars")
    if mode == "native":
        row.update(metrics(package, log))
    return row, answers


def pair(root, scratch, scenario, index, idle_wait, package):
    rows = group(root, scratch, scenario, index, idle_wait, package, ["stock", "native"], sample)
    native, = [r for r in rows if r["mode"] == "native"]
    if package == PROBE:
        expected = (INPUTS, 0, 0)
    else:
        # Independently count when || must skip the second call, outside both measured commands.
        lower = int(subprocess.check_output([scratch / "stock/oracle", "--lower-count"]))
        native["stock_lowercase"] = lower
        expected = (0, INPUTS, INPUTS - lower)
    got = tuple(native[key] for key in ("parser_calls", "lower_calls", "upper_calls"))
    if got != expected or native["dependency_calls"] != sum(expected):
        raise RuntimeError(f"expected native counts {expected}, got {native}")
    return rows


def main():
    benchmark(__doc__, 8, list(CALLS), pair, prepare=prepare, fixtures=(KEEP,), native=CALLS)


if __name__ == "__main__":
    main()
