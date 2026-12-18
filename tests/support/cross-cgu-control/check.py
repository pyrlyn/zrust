"""Stock rustc oracle for a local-Default-LTO call crossing real ARM64 CGU objects."""

import argparse
import json
import platform
from pathlib import Path
import subprocess
import sys
import tempfile


SOURCE = Path(__file__).with_name("main.rs").resolve()
HOST = "aarch64-apple-darwin"
COMMIT = "20fe935d50367c0ff8872c2ebfa050c5c99d9201"
CALLER = "_cgu_probe_hot"
LEAF = "_cgu_probe_leaf"
EXPECTED = "7962e5e55069bc3d"


def run(*command, cwd=None):
    return subprocess.run(
        command, cwd=cwd, check=True, text=True, capture_output=True, timeout=15,
    ).stdout


def verify_toolchain(rustc):
    version = run(rustc, "--version", "--verbose")
    fields = dict(line.split(": ", 1) for line in version.splitlines() if ": " in line)
    if (
        fields.get("host") != HOST
        or fields.get("commit-hash") != COMMIT
        or platform.system() != "Darwin"
        or platform.machine() != "arm64"
    ):
        raise ValueError(f"unsupported toolchain or host for the Mach-O oracle:\n{version}")
    for tool in ("/usr/bin/nm", "/usr/bin/otool"):
        if not Path(tool).is_file():
            raise ValueError(f"unsupported host: required object inspector missing ({tool})")
    return fields


def caller_edge(directory):
    inventory = {}
    for path in sorted(directory.glob("*.rcgu.o")):
        inventory[path] = {
            tuple(fields[-2:])
            for line in run("/usr/bin/nm", "-g", path).splitlines()
            if len(fields := line.split()) >= 2
        }
    callers = [p for p, symbols in inventory.items() if ("T", CALLER) in symbols]
    leaves = [p for p, symbols in inventory.items() if ("T", LEAF) in symbols]
    if len(callers) != 1 or len(leaves) != 1 or callers[0] == leaves[0]:
        raise ValueError(f"expected separate CGUs with one definition each, got {callers=} {leaves=}")
    caller, = callers
    leaf, = leaves
    undefined = ("U", LEAF) in inventory[caller]
    branches = [
        line.strip()
        for line in run("/usr/bin/otool", "-rv", caller).splitlines()
        if "BR26" in line.split() and line.split()[-1] == LEAF
    ]
    if undefined != bool(branches):
        raise ValueError(f"caller symbol/branch disagreement: {undefined=} {branches=}")
    return {"caller_cgu": caller.name, "leaf_cgu": leaf.name, "branch": branches}


def verify_matrix(matrix):
    for mode, row in matrix.items():
        if row["answer"] != EXPECTED:
            raise ValueError(f"{mode}: wrong program answer: {row['answer']!r}")
    if not matrix["off"]["branch"] or matrix["default"]["branch"]:
        raise ValueError("expected a branch only with explicit -C lto=off")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rustc", required=True, type=Path)
    parser.add_argument(
        "--mechanism-control", action="store_true",
        help="disable MIR inlining explicitly; this does not substitute for the default-mode result",
    )
    args = parser.parse_args()
    rustc = args.rustc.absolute()
    toolchain = verify_toolchain(rustc)
    matrix = {}
    with tempfile.TemporaryDirectory(prefix="zrust-cross-cgu-control-") as tmp:
        for mode in ("off", "default"):
            directory = Path(tmp) / mode
            directory.mkdir()
            flags = ["-Clto=off"] if mode == "off" else []
            if args.mechanism_control:
                flags.append("-Zinline-mir=no")
            run(
                rustc, "--crate-name", "cgu_control", "--edition=2024", "-O",
                "-Ccodegen-units=8", "-Csave-temps", *flags, SOURCE, cwd=directory,
            )
            matrix[mode] = caller_edge(directory) | {
                "answer": run(directory / "cgu_control", cwd=directory).strip(),
            }
    verify_matrix(matrix)
    print(json.dumps({
        "fixture": "stock-mechanism-only" if args.mechanism_control else "stock-default",
        "toolchain": toolchain,
        "results": matrix,
    }, indent=2))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        if isinstance(error, subprocess.CalledProcessError):
            print(error.stderr, end="", file=sys.stderr)
        raise SystemExit(str(error))
