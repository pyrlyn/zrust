#!/usr/bin/env python3
"""How much of a build zjit compiled, and what kept the rest on LLVM.

Reads what `zrust-codegen` printed under `ZRUST_ZJIT_VERBOSE` (a Cargo log, or the standard error of a `zrust`
build) and summarizes it:

* the units zjit compiled and the units LLVM compiled after zjit refused them, and the share of zjit;
* the first refusal of each unit, grouped by reason (all that `ZRUST_ZJIT_VERBOSE=1` prints);
* with `ZRUST_ZJIT_VERBOSE=2`, every refusal: how many there are of each reason, in how many units, how many units
  have more than one reason, and how many units each reason keeps on LLVM alone, which fixing that reason would
  move to zjit (and the share zjit would then have).

A reason is the refusal with the names in it (types, symbols, files) replaced by `_`. A name that is a lowercase
identifier is a kind, not a name, and stays: an intrinsic, a cast, an operator, a calling convention. The families of
intrinsics in `FAMILIES` are folded into one reason each unless `--no-families` is given.

Usage:
    ZRUST_ZJIT_VERBOSE=2 cargo build ... 2> build.log
    scripts/zjit_coverage.py build.log [more.log ...] [--top 20] [--json] [--min-coverage 90]
    scripts/zjit_coverage.py build.log --fixed 'registers of mixed kinds' --fixed 'atomic_'

`--fixed <text>` (repeatable, level 2) counts as zjit's every unit whose reasons all contain one of the texts: the
share zjit would have with those reasons fixed together.

Exit code 1 when `--min-coverage` is given and the share of zjit is below it, or when the log has no unit at all.
"""

from __future__ import annotations

import argparse
import collections
import json
import re
import sys

PREFIX = r"^zrust-codegen: (?P<unit>.+?): "
UNIT_ZJIT = re.compile(PREFIX + r"zjit$")
UNIT_LLVM = re.compile(PREFIX + r"LLVM, zjit refused it: (?P<reason>.*)$")
REFUSAL = re.compile(
    PREFIX
    + r"refused (?P<number>\d+)/(?P<total>\d+) in (?:`(?P<item>[^`]*)`|the unit)"
    + r"(?: (?P<at>bb\d+\[\d+\]))?(?: at (?P<span>.+?:\d+:\d+))?: (?P<reason>.*)$"
)
SNIPPET = re.compile(PREFIX + r"    zrmir: (?P<snippet>.*)$")

# What every refusal ends with, which says nothing about the reason.
SUFFIX = " is not supported by zjit"
# The place a first refusal starts with: the function, then the block and the statement.
FIRST_PLACE = re.compile(r"^(?:`[^`]*`: )?(?:bb\d+\[\d+\]: )?")
NAME = re.compile(r"`([^`]*)`")
# What a kind looks like: `atomic_load`, `float_to_int`, `llvm.aarch64.isb`, `preserve_most`.
KIND = re.compile(r"^[a-z][a-z0-9_.]*$")
# Intrinsics that only a feature of zjit as a whole would let through, one reason for each family.
FAMILIES = ("atomic_", "simd_")
DEFAULT_TOP = 25
PERCENT = 100


def reason_of(text: str, families: bool) -> str:
    """The reason of a refusal, with its names replaced by `_` (an intrinsic keeps its own)."""
    text = FIRST_PLACE.sub("", text, count=1)
    if text.endswith(SUFFIX):
        text = text[: -len(SUFFIX)]

    def name(match: re.Match) -> str:
        word = match[1]
        if not KIND.match(word):
            return "`_`"
        if families:
            for family in FAMILIES:
                if word.startswith(family):
                    return f"`{family}*`"
        return f"`{word}`"

    return NAME.sub(name, text)


def read(paths: list[str], families: bool) -> dict:
    zjit_units: set[str] = set()
    first: dict[str, str] = {}
    refusals: dict[str, list[dict]] = collections.defaultdict(list)
    for path in paths:
        with sys.stdin if path == "-" else open(path, encoding="utf-8", errors="replace") as lines:
            for line in lines:
                line = line.rstrip("\n")
                if match := UNIT_ZJIT.match(line):
                    zjit_units.add(match["unit"])
                elif match := UNIT_LLVM.match(line):
                    first[match["unit"]] = reason_of(match["reason"], families)
                elif match := REFUSAL.match(line):
                    refusals[match["unit"]].append(
                        {
                            "item": match["item"] or "",
                            "at": match["at"],
                            "span": match["span"],
                            "reason": reason_of(match["reason"], families),
                        }
                    )
    return {"zjit": zjit_units, "first": first, "refusals": refusals}


def summarize(log: dict, top: int, fixed: list[str]) -> dict:
    zjit_count = len(log["zjit"])
    llvm_count = len(log["first"])
    total = zjit_count + llvm_count
    summary = {
        "units": total,
        "zjit": zjit_count,
        "llvm": llvm_count,
        "coverage": PERCENT * zjit_count / total if total else 0.0,
        "first_reasons": collections.Counter(log["first"].values()).most_common(top),
    }
    refusals = log["refusals"]
    if not refusals:
        return summary
    every = collections.Counter()
    units_with = collections.Counter()
    alone = collections.Counter()
    by_count = collections.Counter()
    for unit, items in refusals.items():
        reasons = {item["reason"] for item in items}
        every.update(item["reason"] for item in items)
        units_with.update(reasons)
        by_count[len(reasons)] += 1
        if len(reasons) == 1:
            alone[next(iter(reasons))] += 1
    summary.update(
        {
            "reported_units": len(refusals),
            "refusals": sum(every.values()),
            "units_by_reason_count": sorted(by_count.items()),
            "freed_by_fixed": sum(
                all(any(text in item["reason"] for text in fixed) for item in items) for items in refusals.values()
            )
            if fixed
            else 0,
            "reasons": [
                {
                    "reason": reason,
                    "refusals": count,
                    "units": units_with[reason],
                    "freed_alone": alone[reason],
                    "coverage_if_fixed": PERCENT * (zjit_count + alone[reason]) / total if total else 0.0,
                }
                for reason, count in sorted(every.items(), key=lambda pair: (-units_with[pair[0]], pair[0]))[:top]
            ],
        }
    )
    return summary


def report(summary: dict) -> str:
    out = [
        f"units: {summary['units']}  zjit: {summary['zjit']}  LLVM: {summary['llvm']}  "
        f"zjit share: {summary['coverage']:.1f}%",
        "",
        "first refusal of each unit:",
    ]
    out += [f"  {count:7d}  {reason}" for reason, count in summary["first_reasons"]]
    if summary.get("fixed"):
        freed = summary["freed_by_fixed"]
        share = PERCENT * (summary["zjit"] + freed) / summary["units"] if summary["units"] else 0.0
        out += ["", f"with {', '.join(summary['fixed'])} fixed: {freed} more units on zjit, zjit share {share:.1f}%"]
    if "refusals" in summary:
        out += [
            "",
            f"every refusal: {summary['refusals']} in {summary['reported_units']} units",
            "units by number of distinct reasons: "
            + ", ".join(f"{reasons}: {units}" for reasons, units in summary["units_by_reason_count"]),
            "",
            "   units  refusals  freed alone  zjit share if fixed  reason",
        ]
        out += [
            f"  {r['units']:6d}  {r['refusals']:8d}  {r['freed_alone']:11d}  {r['coverage_if_fixed']:18.1f}%  {r['reason']}"
            for r in summary["reasons"]
        ]
    return "\n".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("logs", nargs="+", help="logs with zrust-codegen's verbose output; - reads standard input")
    parser.add_argument("--top", type=int, default=DEFAULT_TOP, help="how many reasons to list")
    parser.add_argument("--json", action="store_true", help="print the summary as JSON")
    parser.add_argument("--no-families", action="store_true", help="keep every atomic and SIMD intrinsic apart")
    parser.add_argument("--min-coverage", type=float, help="fail when zjit's share, in percent, is below this")
    parser.add_argument("--fixed", action="append", default=[], help="count the units refused only for reasons with this text as zjit's")
    args = parser.parse_args()

    summary = summarize(read(args.logs, not args.no_families), args.top, args.fixed)
    if args.fixed and "refusals" in summary:
        summary["fixed"] = args.fixed
    print(json.dumps(summary, indent=2) if args.json else report(summary))
    if summary["units"] == 0:
        print("zjit_coverage: no unit in the log; was ZRUST_ZJIT_VERBOSE set?", file=sys.stderr)
        return 1
    if args.min_coverage is not None and summary["coverage"] < args.min_coverage:
        print(f"zjit_coverage: zjit's share {summary['coverage']:.1f}% is below {args.min_coverage}%", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
