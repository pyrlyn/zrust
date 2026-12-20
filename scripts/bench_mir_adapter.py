"""Compare uncached and cached native imports. Zero rounds checks a full cold, hit, edit and hit cycle."""
import bench_mir_native as native
from bench_mir_parser import benchmark
from mir_common import ROOT

MODES = ["stock", "native", "cached"]
NBSP = 0x00A0


def scenarios(root, package):
    yield "cold"
    yield "prepared"
    if package == native.PROBE:
        # Only the private archive changes. Keep the caller and dependency paths
        # fixed so a path-only cache would return stale code.
        source = root / "crates/parser/src/frontmatter.rs"
        original = source.read_text()
        arm = r"| '\u{0085}'"
        if original.count(arm) != 1:
            raise RuntimeError("expected a unique line-break pattern in parser")
        try:
            source.write_text(original.replace(arm, rf"| '\u{{{NBSP:04X}}}' {arm}"))
            yield "edit"
            yield "edit_hit"
        finally:
            # An aborted benchmark may already have discarded the archive.
            if source.exists():
                source.write_text(original)


def sample(root, target, mode, scenario, index, package):
    edited = scenario in ("edit", "edit_hit")
    cached = mode == "cached"
    cache = target.parent / "adapter-cache"
    flags = [f"--adapter-cache={cache}"] if cached else []
    row, answers = native.sample(root, target, mode, scenario, index, package, extra=flags, edited=edited)
    if mode == "stock" and package == native.PROBE:
        # Require exactly the intended bit to change, independently of both runners.
        baseline = target / "original.bin"
        if scenario == "cold":
            baseline.write_bytes(answers)
        expected = bytearray(baseline.read_bytes())
        expected[NBSP] = int(not edited)
        if answers != expected:
            raise RuntimeError("stock parser edit must only change U+00A0")
    if mode != "stock":
        hit = cached and scenario in ("prepared", "edit_hit")
        if (row["cache_hit"] != hit or row["cache_stored"] != (cached and not hit) or
                (row["adapter_build_ns"] == 0) != hit):
            raise RuntimeError(f"wrong adapter path for {mode} {scenario}: {row}")
        if cached:
            entries = list(cache.glob("*.zma"))
            if len(entries) != 1 + int(edited) or any(p.is_symlink() or not p.is_file() for p in entries):
                raise RuntimeError(f"unexpected adapter entries after {scenario}: {entries}")
            row.update(cache_entries=len(entries), cache_bytes=sum(p.stat().st_size for p in entries))
    return row, answers


def triple(root, scratch, scenario, index, idle_wait, package):
    # The runner owns cache creation. The harness owns the enclosing temporary directory.
    scratch.mkdir(mode=0o700, exist_ok=True)
    return native.compare(root, scratch, scenario, index, idle_wait, package, MODES, sample)


if __name__ == "__main__":
    benchmark(__doc__, 9, list(native.CALLS), triple, prepare=native.prepare,
              fixtures=(native.KEEP, ROOT / "shim/src/mir_adapter.rs"), scenarios=scenarios,
              native=native.CALLS, modes=MODES, cached_cargo_fingerprint="content",
              edit="add U+00A0 to parser whitespace")
