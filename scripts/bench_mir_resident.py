"""Compare resident root edits with incremental stock Rust on the pinned parser."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

import bench_mir_parser as parser
import cargo_external
import mir_resident


def stock(root, target):
    env = dict(parser.cargo_env(), CARGO_INCREMENTAL="1", CARGO_TARGET_DIR=str(target),
               CARGO_BUILD_BUILD_DIR=str(target))
    with tempfile.TemporaryFile() as output:
        start = time.perf_counter_ns()
        link = parser.stock_link(root, env, target, "parser")
        built = time.perf_counter_ns()
        subprocess.run(link, cwd=root, env=env, check=True)
        with subprocess.Popen([target / "oracle"], cwd=root, env=env, stdout=output, stderr=subprocess.PIPE) as proc:
            line = proc.stderr.readline()
            first = time.perf_counter_ns()
            if line != b"stock first_result value=0\n" or proc.wait() or proc.stderr.read():
                raise AssertionError(f"invalid stock result {line!r}")
        output.seek(0)
        return first - start, built - start, output.read()


def compare(base, source, rounds, distinct):
    root = base / "ra"
    cargo_external.create(root, source)
    file = root / "crates/parser/src/frontmatter.rs"
    original = file.read_text()
    arm = r"| '\u{0085}'"
    if original.count(arm) != 1:
        raise AssertionError("missing parser whitespace arm")
    cache, target = base / "mir", base / "target"
    env = dict(parser.cargo_env(), CARGO_TARGET_DIR=str(target))
    timing = target / "zrust-mir/cargo-timings/cargo-timing.html"
    times = []
    baseline = None
    with mir_resident.session(root, env, cache, "parser", "is_rust_whitespace") as request:
        for index in range(rounds + 1):
            extra = parser.NBSP if index % 2 else None
            if distinct and index:
                extra = parser.NBSP + index - 1
            if index:
                text = original if extra is None else original.replace(arm, rf"| '\u{{{extra:04X}}}' {arm}")
                file.write_text(text)
            timing.unlink(missing_ok=True)
            # Alternate order. Both tools read the identical edit and use separate targets.
            if index % 2:
                elapsed, table, trace = request()
                rust, build, oracle = stock(root, base / "stock")
            else:
                rust, build, oracle = stock(root, base / "stock")
                elapsed, table, trace = request()
            resident, front = trace["resident"], trace["frontend_done"]
            if not index:
                pid = resident["pid"]
                baseline = oracle
            expected = bytearray(baseline)
            if extra is not None:
                expected[extra] = 1
            if (table != oracle or table != expected or table.count(1) != 11 + int(extra is not None) or
                    trace["native_return"]["entry"] != 33 or trace["result"]["native_calls"] != parser.INPUTS - 32 or
                    resident["pid"] != pid or resident["analyses"] != index + 1 or
                    resident["incremental_loaded"] != int(index > 0) or
                    resident["export_reused"] != int(not distinct and index >= 2) or
                    (distinct and index and (resident["checked_leaf"] != 1 or front["export_ns"] <= 0)) or
                    front["cargo_runs"] != int(index == 0) or timing.exists() != (index == 0) or
                    not front["rechecked"] or not front["warm_stored"] or front["mir_hit"]):
                raise AssertionError(trace)
            print(json.dumps(dict(index=index, added=extra, stock_first_ns=rust, stock_build_ns=build, first_ns=elapsed,
                                  sha256=hashlib.sha256(table).hexdigest(), **resident,
                                  **{k: front[k] for k in ("warm_lookup_ns", "recheck_ns", "warm_store_ns",
                                                           "mir_store_ns", "export_ns", "cargo_runs")})), flush=True)
            if index:
                times.append((rust, elapsed))
        _, hit, trace = request()
        if (hit != table or not trace["frontend_done"]["warm_hit"] or trace["resident"]["checked_leaf"] or
                trace["resident"]["analyses"] != rounds + 1):
            raise AssertionError(trace)
        before = mir_resident.snapshot(cache)
        good = file.read_text()
        file.write_text(good + "\npub fn invalid_type() -> bool { 13 }\n")
        request(reject="E0308")
        if timing.exists() or mir_resident.snapshot(cache) != before:
            raise AssertionError("failed check changed the cache or retried Cargo")
    file.write_text(good)
    with mir_resident.session(root, env, cache, "parser", "is_rust_whitespace") as request:
        _, restored, trace = request()
        if restored != table or trace["resident"]["incremental_loaded"] or trace["frontend_done"]["cargo_runs"]:
            raise AssertionError(trace)
        before = mir_resident.snapshot(cache)
        file.write_text(good + "\npub fn invalid_borrow(){let mut x=0;let a=&x;x=2;let _b=*a;}\n")
        request(reject="E0506")
        if timing.exists() or mir_resident.snapshot(cache) != before:
            raise AssertionError("failed borrow check changed the cache or retried Cargo")
    rust, resident = [statistics.median(values) for values in zip(*times)]
    print(json.dumps(dict(edits=rounds, stock_median_ms=rust / 1e6, resident_median_ms=resident / 1e6,
                          speedup=rust / resident, under_100ms=sum(t < 100_000_000 for _, t in times),
                          rejected=["E0308", "E0506"])))


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--source", required=True, type=Path)
    cli.add_argument("--rounds", type=int, default=5)
    cli.add_argument("--distinct", action="store_true", help="use a new scalar and source body on every edit")
    args = cli.parse_args()
    if args.distinct and args.rounds > 256:
        cli.error("distinct mode supports up to 256 edits")
    if args.rounds < 1:
        cli.error("at least one edit is required")
    print(json.dumps(dict(commit=cargo_external.RUST_ANALYZER["commit"], distinct=args.distinct, load=os.getloadavg(),
                          jobs=os.environ.get("CARGO_BUILD_JOBS"), rustc=Path(parser.RUSTC).parents[1].name)))
    with tempfile.TemporaryDirectory() as tmp:
        compare(Path(tmp).resolve(), args.source, args.rounds, args.distinct)
