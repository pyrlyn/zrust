"""Milliseconds of rustc's compiler thread per area, from macOS `sample` reports of one crate's rebuilds.

`sample <pid> 60 1 -file report.txt` samples every millisecond, so a count of samples is milliseconds of wall time.
Each area is counted at its outermost frame and on its own: an area inside another one is counted in both."""
import argparse
import csv
import re
import sys
from pathlib import Path

# The indent's characters are never digits, so the count starts where the indent ends and nothing backtracks.
LINE = re.compile(r"^([\s+!:|]*)(\d+) (.*)$")
# (area, the code it runs in, a pattern of its outermost frame's mangled name)
AREAS = [
    ("reuse_object: link of each unchanged object", "shim backend.rs reuse_object", r"zrust_shim.*link_or_copy|link_or_copy.*zrust_shim"),
    ("work products: link of each object into the new session", "rustc, from shim backend.rs save_work_products", r"copy_cgu_workproduct_to_incr_comp_cache_dir"),
    ("rlib archive: open and write every object", "rustc, from shim backend.rs link", r"ArArchiveBuilder.*build"),
    ("upstream generic lists: open and decode", "shim early_metadata.rs upstream_list", r"early_metadata13upstream_list"),
    ("local generic list: write", "shim early_metadata.rs write_list", r"early_metadata10write_list"),
    ("encoding of the compiled units", "shim encode.rs", r"zrust_shim6encode10encode_cgu"),
    ("item collection and partitioning", "rustc", r"collect_and_partition_mono_items"),
    ("macro expansion", "rustc and the proc macros", r"MacroExpander12expand_crate"),
    ("crate metadata", "rustc", r"encode_and_write_metadata|encode_metadata"),
    ("dependency graph and query cache", "rustc", r"serialize_dep_graph|encode_query_values|save_dep_graph|persist_result_cache|EncoderState11encode_node"),
]


def frame(line):
    """(depth, samples, name) of a call-graph line naming a function `(in <image>)`, or None for any other line."""
    m = LINE.match(line)
    if not m:
        return None
    name, found, _ = m[3].partition("  (in ")
    return (len(m[1]), int(m[2]), name) if found else None


def compiler_thread(report):
    """(depth, samples, name) of each frame of the thread rustc compiles on; the main thread only waits for it."""
    graph = report.split("Call graph:", 1)[1].split("Total number in stack", 1)[0]
    lines = [found for found in map(frame, graph.splitlines()) if found]
    top = min(depth for depth, _, _ in lines)
    starts = [i for i, (depth, _, _) in enumerate(lines) if depth == top] + [len(lines)]
    threads = [lines[a:b] for a, b in zip(starts, starts[1:])]
    return max((t for t in threads if any("create_and_enter_global_ctxt" in n for _, _, n in t)), key=lambda t: t[0][1])


def areas(reports):
    """Mean samples per report of each area, and of the compiler thread in all."""
    counts = {label: 0 for label, _, _ in AREAS}
    total = 0
    for report in reports:
        frames = compiler_thread(report)
        total += frames[0][1]
        for label, _, pattern in AREAS:
            inside = None
            for depth, samples, name in frames:
                if inside is not None and depth <= inside:
                    inside = None
                if inside is None and re.search(pattern, name):
                    counts[label] += samples
                    inside = depth
    return {label: count / len(reports) for label, count in counts.items()}, total / len(reports)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("reports", nargs="+")
    a = p.parse_args()
    found, total = areas([Path(path).resolve().read_text(errors="replace") for path in a.reports])
    w = csv.writer(sys.stdout)
    w.writerow(["area", "code", "ms_per_rebuild", "share_of_compiler_thread"])
    for label, code, _ in AREAS:
        w.writerow([label, code, round(found[label], 1), f"{100 * found[label] / total:.1f}%"])
    w.writerow(["compiler thread in all", "", round(total, 1), "100%"])


if __name__ == "__main__":
    main()
