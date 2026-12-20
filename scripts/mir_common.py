"""One application profile and event reader for the MIR differential tests and benchmark."""
import os
from pathlib import Path
import re

from bench_lsp import TARGET
from bench_tokio import NIGHTLY_TOOLCHAIN, toolchain_rustc

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / "zig-out/bin"
RUNNER = BIN / "zrust-run-mir"
FIXTURES = ROOT / "tests/mir"
RUSTC = toolchain_rustc(NIGHTLY_TOOLCHAIN)
PROFILE = ["--edition=2024", "--target=" + TARGET, "--crate-type=bin", "-Funsafe-code",
           "-Copt-level=0", "-Cdebug-assertions=yes", "-Coverflow-checks=no",
           "-Cpanic=abort", "-Ccodegen-units=1"]


def environment():
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUSTC_"))}
    return dict(env, ZRUST_RUSTC=RUSTC, ZRUST_BACKEND_AUDIT="1")


def events(log):
    return [(name, {k: int(v) for k, v in (pair.split("=") for pair in payload.split())})
            for name, payload in re.findall(r"^mir (\w+) (.+)$", log, re.MULTILINE)]
