#!/usr/bin/env python3
"""The source lines a debugger finds in the two crates of tests/multi-crate, built by stock rustc and by zrust.

Every line of `dep.rs` and `main.rs` that has code in stock rustc's unoptimized build must have code in zrust's,
whichever code generator made it. The optimized builds, one codegen unit each, are compared and printed. macOS only: the line tables are read from the program's dSYM bundle.

Usage: line-coverage.py <zrust-rustc> <stock rustc>
"""

import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SOURCES = Path(__file__).resolve().parent.parent / "multi-crate"
ROW = re.compile(r"0x[0-9a-f]{16}\s+(\d+)\s+\d+\s+(\d+)\s")
# Name, whether zrust compiles, its code generator, the options.
BUILDS = [
    ("stock", False, None, []),
    ("zjit", True, "zjit", []),
    ("llvm", True, "llvm", []),
    ("stock -O, one unit", False, None, ["-O", "-Ccodegen-units=1"]),
    ("zrust -O, one unit", True, None, ["-O", "-Ccodegen-units=1"]),
]


def lines_of(table: str) -> set[tuple[str, int]]:
    """The (source, line) pairs of the two crates that some address belongs to."""
    names: dict[int, str] = {}
    index, found = 0, set()
    for text in table.splitlines():
        if text.startswith("debug_line["):
            names = {}
        elif match := re.match(r"file_names\[\s*(\d+)\]:", text):
            index = int(match[1])
        elif match := re.match(r'\s+name: "(.*)"', text):
            names[index] = Path(match[1]).name if Path(match[1]).name in ("dep.rs", "main.rs") else ""
        elif (match := ROW.match(text)) and "end_sequence" not in text and int(match[1]) and names.get(int(match[2])):
            found.add((names[int(match[2])], int(match[1])))
    return found


def build(work: Path, zrust: str, stock: str, build: tuple) -> set[tuple[str, int]]:
    name, ours, backend, options = build
    out = work / name.replace(" ", "-")
    out.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_") and k != "RUSTFLAGS"}
    if backend:
        env["ZRUST_BACKEND"] = backend
    compiler = [zrust if ours else stock, "-g", "-Csplit-debuginfo=packed", "--edition", "2024", *options]

    def run(*command: str) -> str:
        done = subprocess.run(command, cwd=out, env=env, text=True, capture_output=True)
        if done.returncode:
            raise SystemExit(f"{name}: {' '.join(command)}\n{done.stderr}")
        return done.stdout

    run(*compiler, "--crate-type", "rlib", "--crate-name", "dep", str(SOURCES / "dep.rs"))
    run(*compiler, "--extern", "dep=libdep.rlib", str(SOURCES / "main.rs"))
    # rustc has `dsymutil` collect the line tables of both crates before it removes the objects of the program.
    return lines_of(run("xcrun", "dwarfdump", "--debug-line", "main.dSYM"))


def main() -> int:
    zrust, stock = (os.path.abspath(path) for path in sys.argv[1:3])
    with tempfile.TemporaryDirectory() as work, ThreadPoolExecutor() as pool:
        found = dict(zip((b[0] for b in BUILDS), pool.map(lambda b: build(Path(work), zrust, stock, b), BUILDS)))
    failed = False
    for name, ours, _, options in BUILDS:
        if not ours:
            continue
        expected = found["stock -O, one unit" if options else "stock"]
        missing = sorted(expected - found[name])
        # Which line an instruction the optimizer moved or merged keeps is the optimizer's choice: shown, not judged.
        failed |= not expected or bool(missing and not options)
        extra = len(found[name] - expected)
        print(f"{name}: {len(expected)} lines in stock, {len(missing)} missing, {extra} more{': ' + repr(missing) if missing else ''}")
    print("line coverage FAILED" if failed else "line coverage ok")
    return int(failed)


if __name__ == "__main__":
    sys.exit(main())
