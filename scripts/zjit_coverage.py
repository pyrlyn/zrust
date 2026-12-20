#!/usr/bin/env python3
"""How much of a build zjit compiled, and what kept the rest on LLVM.

Reads what `zrust-codegen` printed under `ZRUST_ZJIT_VERBOSE` (a Cargo log, or the standard error of a `zrust`
build) and summarizes it:

* the units zjit compiled and the units LLVM compiled after zjit refused them, and the share of zjit;
* the first refusal of each unit, grouped by reason (all that `ZRUST_ZJIT_VERBOSE=1` prints);
* with `ZRUST_ZJIT_VERBOSE=2`, every refusal: how many there are of each reason, in how many units, how many units
  have more than one reason, and how many units each reason keeps on LLVM alone, which fixing that reason would
  move to zjit (and the share zjit would then have);
* the crates with a unit on LLVM, and for each reason the crates it is found in and the crates it alone keeps from
  being all zjit's. A unit's crate is the first part of its file name (`memchr-0123abcd.memchr.5f1e-cgu.0.rcgu.zrmir`
  is `memchr`'s), as rustc names the files of a codegen unit.

A reason is the refusal with the names in it (types, symbols, files) replaced by `_`. A name that is a lowercase
identifier is a kind, not a name, and stays: an intrinsic, a cast, an operator, a calling convention. The families of
intrinsics in `FAMILIES` are folded into one reason each unless `--no-families` is given.

Usage:
    ZRUST_ZJIT_VERBOSE=2 cargo build ... 2> build.log
    scripts/zjit_coverage.py [--top 20] [--json] [--min-coverage 90] < build.log
    scripts/zjit_coverage.py --fixed 'registers of mixed kinds' --fixed 'atomic_' < build.log

The log comes on standard input; several logs go in with `cat a.log b.log | scripts/zjit_coverage.py`.
Each observed compilation is counted, including repeated CGU names. Coverage is only of units reported by the
compiler; optimized/LLVM-only paths and reused objects can be absent from the verbose log. It does not establish
that a build is native-only.

`--fixed <text>` (repeatable, level 2) counts as zjit's every unit whose reasons all contain one of the texts: the
share zjit would have with those reasons fixed together.

`--require-full-refusals` rejects a log missing the full numbered level-2 refusal sequence for any reported
fallback, including orphan or malformed sequences. Use this for a refusal inventory before ranking fixes. An
absent fallback is not proof that no LLVM work occurred; check the build exit status and provider independently.

Exit code 1 when a requested gate fails or when the log has no unit at all.
"""

from __future__ import annotations

import argparse
import collections
import json
import re
import sys
import typing

PREFIX = r"^zrust-codegen: (?P<unit>(?:(?!: ).)+): "
UNIT_ZJIT = re.compile(PREFIX + r"zjit$")
UNIT_LLVM = re.compile(PREFIX + r"LLVM, zjit refused it: (?P<reason>.*)$")
REFUSAL = re.compile(
    PREFIX
    + r"refused (?P<number>\d+)/(?P<total>\d+) in (?:`(?P<item>[^`]*)`|the unit)"
    + r"(?: (?P<at>bb\d+\[\d+\]))?(?: at (?P<span>.+?:\d+:\d+))?: (?P<reason>.*)$"
)
SNIPPET = re.compile(PREFIX + r"    zrmir: (?P<snippet>.*)$")
# What `ZRUST_CACHE_VERBOSE` has the backend print of its object cache: a line about no unit.
CACHE = re.compile(r"^zrust-codegen: object cache: \d+ hits, \d+ misses$")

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
# Cargo's `-C extra-filename`, which follows the crate's name in the files of its units.
EXTRA_FILENAME = re.compile(r"-[0-9a-f]{8,}$")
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


def crate_of(unit: str) -> str:
    """The crate a unit is of: the first part of its file name, without Cargo's hash."""
    name = unit.replace("\\", "/").rsplit("/", 1)[-1].split(".", 1)[0]
    return EXTRA_FILENAME.sub("", name)


def read(lines: typing.Iterable[str], families: bool) -> dict:
    zjit_count = 0
    first: dict[int, str] = {}
    crates: dict[int, str] = {}
    # Each fallback line starts a new observation; identical unit names can recur across builds. Details follow
    # their most recent fallback. Do not merge different attempts or treat a partial sequence as a complete one.
    last_fallback: dict[str, int] = {}
    refusals: dict[int, list[dict]] = collections.defaultdict(list)
    totals: dict[int, int] = {}
    invalid: set[int] = set()
    orphan_details = 0
    uncertain = set()
    for line in lines:
        line = line.rstrip("\r\n")
        if match := UNIT_ZJIT.match(line):
            zjit_count += 1
            last_fallback.pop(match["unit"], None)
        elif match := UNIT_LLVM.match(line):
            observation = len(first)
            first[observation] = reason_of(match["reason"], families)
            crates[observation] = crate_of(match["unit"])
            last_fallback[match["unit"]] = observation
        elif match := REFUSAL.match(line):
            observation = last_fallback.get(match["unit"])
            if observation is None:
                uncertain.add(crate_of(match["unit"]))
                orphan_details += 1
                continue
            number, total = int(match["number"]), int(match["total"])
            items = refusals[observation]
            if total < 1 or number != len(items) + 1 or number > total or totals.setdefault(observation, total) != total:
                invalid.add(observation)
            items.append(
                {
                    "item": match["item"] or "",
                    "at": match["at"],
                    "span": match["span"],
                    "reason": reason_of(match["reason"], families),
                }
            )
        elif CACHE.match(line):
            continue
        elif not SNIPPET.match(line) and (match := re.match(PREFIX, line)):
            # Strict failures and partial records have no known provider outcome.
            uncertain.add(crate_of(match["unit"]))
            last_fallback.pop(match["unit"], None)
    complete = {
        observation: items
        for observation, items in refusals.items()
        if observation not in invalid and len(items) == totals.get(observation, 0)
    }
    return {
        "uncertain": uncertain,
        "zjit": zjit_count,
        "first": first,
        "crates": crates,
        "refusals": complete,
        "incomplete_refusals": len(first) - len(complete),
        "orphan_details": orphan_details,
    }


def summarize(log: dict, top: int, fixed: list[str]) -> dict:
    zjit_count = log["zjit"]
    llvm_count = len(log["first"])
    total = zjit_count + llvm_count
    summary = {
        "units": total,
        "zjit": zjit_count,
        "llvm": llvm_count,
        "coverage": PERCENT * zjit_count / total if total else 0.0,
        "first_reasons": collections.Counter(log["first"].values()).most_common(top),
        "llvm_crates": sorted(collections.Counter(log["crates"].values()).items(), key=lambda pair: (-pair[1], pair[0])),
        "incomplete_refusal_units": log["incomplete_refusals"],
        "orphan_details": log["orphan_details"],
    }
    if log["uncertain"]:
        summary["uncertain_crates"] = sorted(log["uncertain"])
    refusals = log["refusals"]
    incomplete = log["uncertain"] | {crate for unit, crate in log["crates"].items() if unit not in refusals}
    if not refusals:
        return summary
    every = collections.Counter()
    units_with = collections.Counter()
    alone = collections.Counter()
    by_count = collections.Counter()
    crate_reasons: dict[str, set[str]] = collections.defaultdict(set)
    for unit, items in refusals.items():
        reasons = {item["reason"] for item in items}
        crate_reasons[log["crates"][unit]] |= reasons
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
                    "crates": sorted(crate for crate, found in crate_reasons.items() if reason in found),
                    "crates_freed_alone": sorted(crate for crate, found in crate_reasons.items() if crate not in incomplete and found == {reason}),
                    "coverage_if_fixed": PERCENT * (zjit_count + alone[reason]) / total if total else 0.0,
                }
                for reason, count in sorted(every.items(), key=lambda pair: (-units_with[pair[0]], pair[0]))[:top]
            ],
        }
    )
    return summary


def report(summary: dict) -> str:
    out = [
        f"observed units: {summary['units']}  zjit: {summary['zjit']}  LLVM: {summary['llvm']}  "
        f"zjit share: {summary['coverage']:.1f}%",
        "",
        "first refusal of each unit:",
    ]
    out += [f"  {count:7d}  {reason}" for reason, count in summary["first_reasons"]]
    if summary.get("uncertain_crates"):
        out.append("unclassified records in: " + ", ".join(summary["uncertain_crates"]))
    if summary["llvm_crates"]:
        out += ["", f"crates with a unit on LLVM ({len(summary['llvm_crates'])}): "
                + ", ".join(f"{crate} ({units})" for crate, units in summary["llvm_crates"])]
    if summary.get("fixed"):
        freed = summary["freed_by_fixed"]
        share = PERCENT * (summary["zjit"] + freed) / summary["units"] if summary["units"] else 0.0
        out += ["", f"with {', '.join(summary['fixed'])} fixed: {freed} more units on zjit, zjit share {share:.1f}%"]
    if summary["incomplete_refusal_units"] or summary["orphan_details"]:
        out += [
            "",
            f"incomplete refusal units: {summary['incomplete_refusal_units']}; orphan details: {summary['orphan_details']}",
            "fix estimates use only complete refusal sequences",
        ]
    if "refusals" in summary:
        out += [
            "",
            f"every refusal: {summary['refusals']} in {summary['reported_units']} units",
            "units by number of distinct reasons: "
            + ", ".join(f"{reasons}: {units}" for reasons, units in summary["units_by_reason_count"]),
            "",
            "   units  refusals  freed alone  zjit share if fixed  crates  crates freed alone  reason",
        ]
        out += [
            f"  {r['units']:6d}  {r['refusals']:8d}  {r['freed_alone']:11d}  {r['coverage_if_fixed']:18.1f}%"
            f"  {len(r['crates']):6d}  {len(r['crates_freed_alone']):18d}  {r['reason']}"
            for r in summary["reasons"]
        ]
        out += ["", "crates of each reason:"]
        out += [f"  {r['reason']}: {', '.join(r['crates'])}" for r in summary["reasons"]]
    return "\n".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--top", type=int, default=DEFAULT_TOP, help="how many reasons to list")
    parser.add_argument("--json", action="store_true", help="print the summary as JSON")
    parser.add_argument("--no-families", action="store_true", help="keep every atomic and SIMD intrinsic apart")
    parser.add_argument("--min-coverage", type=float, help="fail when zjit's share, in percent, is below this")
    parser.add_argument("--require-full-refusals", action="store_true", help="fail unless every reported fallback has its full level-2 refusal sequence")
    parser.add_argument("--fixed", action="append", default=[], help="count the units refused only for reasons with this text as zjit's")
    args = parser.parse_args()

    summary = summarize(read(sys.stdin, not args.no_families), args.top, args.fixed)
    if args.fixed and "refusals" in summary:
        summary["fixed"] = args.fixed
    print(json.dumps(summary, indent=2) if args.json else report(summary))
    if summary["units"] == 0:
        print("zjit_coverage: no unit in the log; was ZRUST_ZJIT_VERBOSE set?", file=sys.stderr)
        return 1
    if (args.require_full_refusals or args.min_coverage is not None) and (
        summary.get("uncertain_crates") or summary["orphan_details"]
    ):
        print("zjit_coverage: unclassified or orphan records", file=sys.stderr)
        return 1
    if args.require_full_refusals and summary["incomplete_refusal_units"]:
        print("zjit_coverage: incomplete level-2 refusal inventory", file=sys.stderr)
        return 1
    if args.min_coverage is not None and summary["coverage"] < args.min_coverage:
        print(f"zjit_coverage: zjit's share {summary['coverage']:.1f}% is below {args.min_coverage}%", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
