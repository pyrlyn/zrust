"""Compare uncached and cached native imports. Zero rounds checks a full cold, hit, edit and hit cycle."""
import bench_mir_native as native
from bench_mir_parser import MIR_MODES, NBSP, benchmark
from mir_common import ROOT

MODES = ["stock", "native", "cached"]


def replace_once(source, before, after):
    original = source.read_text()
    if original.count(before) != 1:
        raise RuntimeError(f"expected a unique pattern in {source}")
    source.write_text(original.replace(before, after))
    return original


def edit(source, before, after):
    original = replace_once(source, before, after)
    try:
        yield "edit"
        yield "edit_hit"
        # Local verification only: artifacts deleted with the edit in place, then the source restored.
        yield "deleted_private"
        yield "deleted_cargo"
        source.write_text(original)
        yield "revert"
    finally:
        # An aborted benchmark may already have discarded the archive.
        if source.exists():
            source.write_text(original)


def scenarios(root, package, *, edit_parser=False):
    yield "cold"
    yield "prepared"
    if package == native.PROBE or (package == "parser" and edit_parser):
        # The same edit changes a native dependency for the probe and a local
        # leaf for the direct parser run. Keep every artifact path fixed.
        source = root / "crates/parser/src/frontmatter.rs"
        arm = r"| '\u{0085}'"
        yield from edit(source, arm, rf"| '\u{{{NBSP:04X}}}' {arm}")


def check_edit(target, package, scenario, answers, *, unchanged=False):
    # Require exactly the intended bit to change, independently of both runners.
    baseline = target / "original.bin"
    if scenario == "cold":
        baseline.write_bytes(answers)
    expected = bytearray(baseline.read_bytes())
    if not unchanged:
        expected[NBSP] = int((package == native.PROBE) != (scenario in ("edit", "edit_hit", "deleted_private", "deleted_cargo")))
    if answers != expected:
        raise RuntimeError(f"unexpected stock {package} table for {scenario}")


def entry_stats(cache, extension, expected):
    entries = list(cache.glob(f"*.{extension}"))
    if len(entries) not in expected or any(p.is_symlink() or not p.is_file() for p in entries):
        raise RuntimeError(f"unexpected cache entries under {cache}: {entries}")
    return len(entries), sum(p.stat().st_size for p in entries)


def sample(root, target, mode, scenario, index, package, *, extra=(), transitive=None):
    edited = scenario in ("edit", "edit_hit", "deleted_private", "deleted_cargo")
    dependency_edit = package == native.PROBE and edited
    cached = mode == "cached" or mode in MIR_MODES
    cache = target.parent / f"{mode}-adapter-cache"
    flags = [f"--adapter-cache={cache}"] if cached else []
    # An unchanged result still requires fresh dependency artifacts.
    unchanged = transitive is not None and transitive.upstream
    row, answers = native.sample(root, target, mode, scenario, index, package, extra=[*flags, *extra],
                                 edited=edited and not unchanged, transitive=transitive)
    if mode == "stock":
        check_edit(target, package, scenario, answers, unchanged=unchanged)
    elif scenario in ("deleted_private", "deleted_cargo", "revert"):
        pass  # Local verification: record the path, compare only the answers.
    else:
        # Changing the root alone preserves the adapter's import contract.
        hit = cached and scenario != "cold" and not (package == native.PROBE and scenario == "edit")
        elapsed = row["adapter_build_ns"]
        if (row["cache_hit"] != hit or row["cache_stored"] != (cached and not hit) or
                (elapsed != 0 if hit else elapsed <= 0)):
            raise RuntimeError(f"wrong adapter path for {mode} {scenario}: {row}")
        if cached:
            row["cache_entries"], row["cache_bytes"] = entry_stats(cache, "zma", {1 + int(dependency_edit)})
    return row, answers


def triple(root, scratch, scenario, index, idle_wait, package, *, modes=MODES, run=sample):
    # The runner owns cache creation. The harness owns the enclosing temporary directory.
    scratch.mkdir(mode=0o700, exist_ok=True)
    return native.compare(root, scratch, scenario, index, idle_wait, package, modes, run)


if __name__ == "__main__":
    benchmark(__doc__, 9, list(native.CALLS), triple, prepare=native.prepare,
              fixtures=(native.KEEP, ROOT / "shim/src/mir_adapter.rs"), scenarios=scenarios,
              native=native.CALLS, modes=MODES, cached_cargo_fingerprint="content",
              edit="add U+00A0 to parser whitespace")
