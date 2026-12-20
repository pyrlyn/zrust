#!/usr/bin/env python3
"""Run a fixed choice of rustc's own run-pass tests through ZRust and hold it to a pass rate (docs/UPSTREAM_TESTS.md).

`select` writes `tests/ui-subset.txt`, `run` runs what it lists. The comparison with stock rustc, the accounting of the
code generator and the guards are those of `rust_upstream_suite.py`.
"""
from __future__ import annotations

import argparse
import collections
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import rust_upstream_suite as suite

SUBSET = suite.REPO / "tests/ui-subset.txt"
COUNT = 500
MIN_PASS_PERCENT = 90
CASE = {"mode": "run-pass"}
PATH = re.compile(r"tests/ui/[A-Za-z0-9_./-]+\.rs")
# Nobody reads 500 sources before they run, so a source that can touch anything but its own process is not chosen, nor
# one that is more than its file. The words are looked for in comments too: losing a test costs nothing.
OUTSIDE = re.compile(r"\b(fs|net|process|env|os)::|\b(fs|net|process|env|os)\b\s*[,}]|extern\s+\"|extern\s*\{|\basm!|"
                     r"\binclude(_str|_bytes)?!|#\[path|^\s*(pub\s+)?mod\s+\w+;|\blibc\b|\bno_(main|std|core)\b|"
                     r"extern\s+crate", re.M)
HEADER = """\
# Tests of rustc's tests/ui that ZRust runs (`mise run ui-subset`, docs/UPSTREAM_TESTS.md).
# Written by `python3 scripts/rust_ui_subset.py select`; what a person adds are the two kinds of notes, and it keeps them:
#   skip <path>: <reason>    not a test here, the next one is taken in its place
#   fails <path>: <reason>   a known failure
"""


class Subset:
    def __init__(self, text):
        self.cases, self.skips, self.fails = [], {}, {}
        for line in text.splitlines():
            if not line or line.startswith("#"):
                continue
            first, _, rest = line.partition(" ")
            if first in ("skip", "fails"):
                path, _, reason = rest.partition(": ")
                notes = self.skips if first == "skip" else self.fails
                if not PATH.fullmatch(path) or not reason or path in notes:
                    raise ValueError(f"invalid note: {line}")
                notes[path] = reason
            else:
                path = rest.strip()
                if not suite.HEX64.fullmatch(first) or not PATH.fullmatch(path) or ".." in path:
                    raise ValueError(f"invalid case: {line}")
                self.cases.append({**CASE, "path": path, "sha256": first})
        paths = {case["path"] for case in self.cases}
        if len(paths) != len(self.cases):
            raise ValueError("a test is listed twice")
        if not self.fails.keys() <= paths or self.skips.keys() & paths:
            raise ValueError("a note is about a test that is not listed, or a skipped test is")

    def text(self):
        notes = [f"{kind} {path}: {reason}\n" for kind, of in (("skip", self.skips), ("fails", self.fails))
                 for path, reason in sorted(of.items())]
        return HEADER + "".join(notes) + "".join(f"{case['sha256']}  {case['path']}\n" for case in self.cases)


def eligible(text):
    return suite.unsupported_directive(text, CASE) is None and not OUTSIDE.search(text)


def spread(items, count):
    """`count` of the items at even distances, all of them if there are no more."""
    return items if len(items) <= count else [items[i * len(items) // count] for i in range(count)]


def sources(repository, revision):
    """Every Rust file under tests/ui at the revision, from the object store: reading 22,000 files is far slower."""
    def git(*args, **kwargs):
        return subprocess.run(["git", "-C", str(repository), *args], check=True, stdout=subprocess.PIPE, **kwargs).stdout
    entries = [line.split("\t") for line in git("ls-tree", "-r", revision, "tests/ui", text=True).splitlines()]
    entries = [(meta.split()[2], path) for meta, path in entries if path.endswith(".rs")]
    blobs = git("cat-file", "--batch", input="".join(f"{blob}\n" for blob, _ in entries).encode())
    at = 0
    for _, path in entries:
        end = blobs.index(b"\n", at)
        size = int(blobs[at:end].split()[2])
        yield path, blobs[end + 1:end + 1 + size]
        at = end + 2 + size


def select(args):
    revision = suite.load_manifest()["revision"]
    old = Subset(SUBSET.read_text() if SUBSET.exists() else "")
    found, modules = {}, set()
    for path, raw in sources(args.rust, revision):
        if b"run-pass" in raw and PATH.fullmatch(path) and eligible(raw.decode(errors="replace")):
            found[path] = hashlib.sha256(raw).hexdigest()
            if not re.search(rb"\bfn\s+main\b", raw):  # A module of another test, which says `run-pass` all the same.
                modules.add(path)
    # What cannot be a test gives its place to the next one, so that the others stay where they were.
    order = sorted(found)
    chosen = []
    for path in spread(order, COUNT):
        at = order.index(path)
        while at < len(order) and (order[at] in modules or order[at] in old.skips or order[at] in chosen):
            at += 1
        if at < len(order):
            chosen.append(order[at])
    new = Subset("")
    new.cases = [{**CASE, "path": path, "sha256": found[path]} for path in sorted(chosen)]
    new.skips = old.skips
    new.fails = {path: reason for path, reason in old.fails.items() if path in chosen}
    SUBSET.write_text(new.text())
    print(f"{len(new.cases)} of {len(found) - len(modules)} eligible tests")
    return 0


def verdict(rows, backend, fails):
    """The share of passes, and what has to change before the run counts as good."""
    problems = []
    passed = 0
    for row in rows:
        path, result = row["path"], row[backend]
        if row["stock"]["status"] != "PASS":
            problems.append(f"{path}: stock rustc does not pass it: {row['stock']['reason']}")
        elif result["status"] == "PASS":
            passed += 1
            if backend == "auto" and path in fails:
                problems.append(f"{path}: listed as a failure and passes")
        elif not (path in fails or backend == "zjit" and result["provider"] == "strict-refused"):
            problems.append(f"{path}: {result['reason']}")
    percent = 100 * passed / len(rows) if rows else 0
    if backend == "auto" and percent < MIN_PASS_PERCENT:
        problems.append(f"{percent:.1f}% pass, {MIN_PASS_PERCENT}% have to")
    return passed, percent, problems


def same_every_time(text, first, again):
    """Whether what a test prints can be compared at all. rustc's harness asks a run-pass test for its exit status only."""
    if re.search(r"\bthread\b", text):  # The order of the lines is the scheduler's, and two runs may agree by chance.
        return False
    return (first["stdout"] == again["stdout"] and
            suite.without_thread_ids(first["stderr"]) == suite.without_thread_ids(again["stderr"]))


def why(build, execution):
    """The end of what the failed step said, so that a hosted run's log is enough to start from."""
    if execution is None:
        errors = [message for _, message in suite.diagnostic_errors(build["stderr"])]
        said = "\n".join(errors) or suite.audit_text(build["stderr"])
    else:
        said = f"exit {execution['rc']}\n" + (execution["stderr"] or execution["stdout"]).decode(errors="replace")
    return "".join(f"\n    {line}" for line in said.strip().splitlines()[-12:])


def run(args):
    if os.name != "posix" or args.jobs < 1:
        raise ValueError("the runner needs a POSIX host and at least one job")
    subset = Subset(SUBSET.read_text())
    manifest = {**suite.load_manifest(), "cases": subset.cases}
    checkout, out = args.checkout.expanduser().resolve(), args.out.expanduser().resolve()
    if out.exists() or checkout.is_relative_to(out) or out.is_relative_to(checkout):
        raise ValueError("the report needs a new directory outside of the checkout")
    driver = suite.REPO / "zig-out/bin/zrust"
    if not driver.is_file():
        raise ValueError("build ZRust first")
    stock = ["rustup", "run", manifest["nightly"], "rustc"]
    if f"commit-hash: {manifest['revision']}" not in suite.checked([*stock, "-vV"], suite.REPO).splitlines():
        raise ValueError("the toolchain is not of the pinned commit")
    guard = lambda: suite.resource_reason((checkout, out), args.min_free_gib, args.max_load)
    if guard():
        raise ValueError(guard())
    suite.prepare_checkout(checkout, manifest)
    out.mkdir(parents=True)
    backends = {"auto": ["auto"], "strict": ["zjit"], "both": ["auto", "zjit"]}[args.mode]

    def one(numbered):
        index, case = numbered
        source, text = suite.verify_case(checkout, case)
        if not eligible(text):
            raise ValueError(f"not eligible: {case['path']}")
        if guard():
            raise RuntimeError(guard())
        case = {**case, "edition": suite.edition(text)}
        work = out / f"{index:03d}-{source.stem}"
        expected = suite.run_case(case, source, work / "stock", stock, None, args.timeout)
        good = suite.compiled_expected(case, expected[0]) and suite.runtime_expected(case, expected[1])
        printed = good and same_every_time(text, expected[1], suite.execute(
            [work / "stock/output"], work / "stock", suite.clean_env(), args.timeout))
        row = {"path": case["path"], "output_compared": printed,
               "stock": {"status": "PASS" if good else "FAIL", "reason": "ok" if good else "it fails to build or run"}}
        for backend in backends:
            if not good:
                row[backend] = suite.skip("no result to compare with")
                continue
            candidate = suite.run_case(case, source, work / backend, [driver, "rustc"], backend, args.timeout)
            compared = candidate
            if not printed and candidate[1]:
                compared = candidate[0], {**candidate[1], **{key: expected[1][key] for key in ("stdout", "stderr")}}
            row[backend] = suite.compare(case, expected, compared, backend)
            if row[backend]["status"] != "PASS":
                row[backend]["reason"] += why(*candidate)
        return row

    with ThreadPoolExecutor(args.jobs) as pool:
        rows = list(pool.map(one, enumerate(subset.cases)))
    (out / "report.json").write_text(json.dumps(
        {"upstream_revision": manifest["revision"], "zrust_revision": suite.git(suite.REPO, "rev-parse", "HEAD"),
         "summary": suite.summarize(rows, backends), "rows": rows}, indent=2) + "\n")
    bad = False
    for backend in backends:
        passed, percent, problems = verdict(rows, backend, subset.fails)
        providers = collections.Counter(row[backend]["provider"] for row in rows)
        print(f"{backend}: {passed} of {len(rows)} pass ({percent:.1f}%), "
              + ", ".join(f"{count} {provider}" for provider, count in providers.most_common()))
        print("".join(f"  {problem}\n" for problem in problems), end="")
        bad |= bool(problems)
    return int(bad)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(required=True)
    choose = commands.add_parser("select", help="write tests/ui-subset.txt")
    choose.add_argument("rust", type=Path, help="a rust-lang/rust repository that has the pinned commit")
    choose.set_defaults(call=select)
    runner = commands.add_parser("run", help="run the tests of tests/ui-subset.txt")
    runner.add_argument("--checkout", type=Path, required=True, help="new or owned sparse checkout of the tests")
    runner.add_argument("--out", type=Path, required=True, help="new directory for the report")
    runner.add_argument("--mode", choices=("auto", "strict", "both"), default="auto")
    runner.add_argument("--jobs", type=int, default=1)
    runner.add_argument("--timeout", type=int, default=60, help="seconds for one build or run")
    runner.add_argument("--min-free-gib", type=float, default=25)
    runner.add_argument("--max-load", type=float, default=20)
    runner.set_defaults(call=run)
    args = parser.parse_args()
    return args.call(args)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, OSError, subprocess.CalledProcessError) as error:
        print(f"rust-ui-subset: {error}", file=sys.stderr)
        sys.exit(2)
