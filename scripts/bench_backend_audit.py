#!/usr/bin/env python3
"""Run a small cold native/mixed/optimized provider baseline against the pinned stock compiler.

A new output directory is required. Every case builds an existing repository fixture with one CGU
and one codegen worker, requested full debug info and a fresh output path. There is no Cargo or object
cache. Stock and backend executables must agree on exit status, stdout and stderr where compilation is
expected to succeed. Expected strict refusals are recorded as such, not benchmark successes.
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
import platform
from pathlib import Path
import subprocess
import sys
import time

import backend_audit
import zjit_coverage

REPO = Path(__file__).resolve().parent.parent
NIGHTLY = "nightly-2026-11-24"


@dataclass(frozen=True)
class Case:
    name: str
    source: str
    backend: str
    opt: str
    expectation: str


CASES = (
    Case("hello-native", "tests/run-pass/hello.rs", "zjit", "0", "native"),
    Case("hello-optimized", "tests/run-pass/hello.rs", "auto", "2", "llvm"),
    Case("hello-optimized-strict", "tests/run-pass/hello.rs", "zjit", "2", "refuse"),
    Case("variadic-call-mixed", "tests/zjit-refusals/variadic_call.rs", "auto", "0", "fallback"),
    Case("variadic-call-strict", "tests/zjit-refusals/variadic_call.rs", "zjit", "0", "refuse"),
    *((Case("wide-rust-pair-arg-native", "tests/run-pass/wide_pair_arg.rs", "zjit", "0", "native"),)
      if ((platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64")) or
          (platform.system() == "Linux" and platform.machine() == "x86_64")) else ()),
    Case("simd-float-compare-mixed", "tests/run-pass/simd_float.rs", "auto", "0", "native"),
    Case("simd-float-compare-strict", "tests/run-pass/simd_float.rs", "zjit", "0", "native"),
    Case("simd-byte-splat-memory-native", "tests/run-pass/simd_byte_splat_memory.rs", "zjit", "0", "native"),
    Case("wide-tag-popcount-native", "tests/run-pass/wide_tag_popcount.rs", "zjit", "0", "native"),
    Case("ptr-mask-native", "tests/run-pass/ptr_mask.rs", "zjit", "0", "native"),
    *((Case("aarch64-isb-native", "tests/run-pass/aarch64_isb.rs", "zjit", "0", "native"),)
      if platform.machine() in ("arm64", "aarch64") else ()),
    *((Case("darwin-fixed-variadic-native", "tests/run-pass/darwin_fixed_variadic.rs", "zjit", "0", "native"),)
      if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else ()),
    # The first native helper emitter is explicitly Apple AArch64; elsewhere the fixture must still work via LLVM.
    Case("atomics-with-helpers", "tests/run-pass/atomics.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
    Case("atomic-leaf", "tests/run-pass/atomic_leaf.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
    Case("atomic-rmw-leaf", "tests/run-pass/atomic_rmw_leaf.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
    Case("atomic-cas-leaf", "tests/run-pass/atomic_cas_leaf.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
    Case("atomic-bitwise-leaf", "tests/run-pass/atomic_bitwise_leaf.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
    Case("atomic-minmax-leaf", "tests/run-pass/atomic_minmax_leaf.rs", "zjit", "0",
         "native" if platform.system() == "Darwin" and platform.machine() in ("arm64", "aarch64") else "helpers"),
)


def audit_env(backend):
    # An existing shell's ZRust settings must not turn a cold strict test into a cache hit, dump or instrumented build.
    env = {name: value for name, value in os.environ.items() if not name.startswith("ZRUST_")}
    env.update(ZRUST_BACKEND=backend, ZRUST_BACKEND_AUDIT="1", ZRUST_ZJIT_VERBOSE="2", ZRUST_CODEGEN_THREADS="1")
    return env


def run(command, cwd, env, timeout):
    started = time.monotonic()
    try:
        result = subprocess.run(command, cwd=cwd, env=env, capture_output=True, timeout=timeout)
        return {"rc": result.returncode, "stdout": result.stdout, "stderr": result.stderr,
                "seconds": time.monotonic() - started, "timed_out": False}
    except subprocess.TimeoutExpired as expired:
        return {"rc": -1, "stdout": expired.stdout or b"", "stderr": expired.stderr or b"",
                "seconds": time.monotonic() - started, "timed_out": True}


def assessment(case, result, runtime_matches):
    """The fixture contract, independent of compiler execution. Unknown/missing audit data fails closed."""
    stderr = result["stderr"].decode(errors="replace")
    entries = backend_audit.read(stderr.splitlines())
    counts = backend_audit.summarize(entries)
    totals = counts["totals"]
    refusal = zjit_coverage.summarize(zjit_coverage.read(stderr.splitlines(), True), 25, [])
    # Exactly one fresh shim invocation for this single crate. Unit count includes its optional allocator module.
    common = len(entries) == 1 and totals["units"] > 0 and totals["cache"] == 0 and not result.get("timed_out", False)
    if case.expectation == "refuse":
        # An optimized or unsupported strict build must refuse rather than invoke any LLVM service.
        passed = (common and result["rc"] != 0 and totals["success"] == 0
                  and all(totals[name] == 0 for name in backend_audit.FIELDS[4:])
                  and ("not supported by zjit" in stderr or "zjit writes only unoptimized" in stderr))
    else:
        common = common and result["rc"] == 0 and totals["success"] == 1 and runtime_matches
        accounted = totals["native"] + totals["llvm_compile"] == totals["units"]
        if case.expectation == "native":
            passed = common and counts["native_invocations"] == 1
        elif case.expectation == "llvm":
            passed = common and accounted and totals["llvm_compile"] > 0
        elif case.expectation == "fallback":
            passed = (common and accounted and totals["llvm_compile"] > 0 and refusal["llvm"] > 0
                      and refusal["incomplete_refusal_units"] == 0 and refusal["orphan_details"] == 0)
        elif case.expectation == "helpers":
            passed = (common and accounted and totals["native"] == totals["units"]
                      and totals["llvm_helpers"] > 0 and totals["llvm_compile"] == 0)
        else:
            raise ValueError(f"unknown fixture expectation: {case.expectation}")
    return {"case": case.name, "expectation": case.expectation, "build_rc": result["rc"],
            "build_seconds": result["seconds"], "timed_out": result.get("timed_out", False), "audit": counts, "refusals": refusal,
            "runtime_matches_stock": runtime_matches, "passed": bool(passed)}


def fixture_flags(case):
    return [str(REPO / case.source), "--edition=2024", "-Ccodegen-units=1", "-Cdebuginfo=2", f"-Copt-level={case.opt}"]


def save_log(path, result):
    path.with_suffix(".stdout").write_bytes(result["stdout"])
    path.with_suffix(".stderr").write_bytes(result["stderr"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new scratch directory; never overwrite an existing run")
    parser.add_argument("--timeout", type=int, default=60, help="timeout in seconds for each compile/run")
    args = parser.parse_args()
    if args.timeout < 1:
        parser.error("timeout must be positive")
    driver = REPO / "zig-out/bin/zrust"
    if not driver.is_file():
        parser.error("build this checkout with mise run build first")
    out = args.out.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=False)
    stock = ["rustup", "run", NIGHTLY, "rustc"]
    installed = REPO / "zig-out"
    binaries = [driver, installed / "bin/zrust-codegen", *sorted((installed / "lib").glob("*zrust*"))]
    metadata = {"nightly": NIGHTLY, "platform": platform.platform(), "load_before": os.getloadavg(),
                "stock_version": subprocess.check_output([*stock, "-vV"], cwd=REPO, text=True).strip(),
                "installed_sha256": {str(path.relative_to(installed)): hashlib.sha256(path.read_bytes()).hexdigest()
                                     for path in binaries if path.is_file()},
                "revision": subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=REPO, text=True).strip(),
                "rows": []}
    for case in CASES:
        work = out / case.name
        work.mkdir()
        reference_exe = work / "stock"
        candidate_exe = work / "zrust"
        flags = fixture_flags(case)
        env = audit_env(case.backend)
        candidate = run([str(driver), "rustc", *flags, "-o", str(candidate_exe)], work, env, args.timeout)
        save_log(work / "candidate-build", candidate)
        matches = None
        if case.expectation != "refuse":
            reference = run([*stock, *flags, "-o", str(reference_exe)], work, env, args.timeout)
            save_log(work / "stock-build", reference)
            matches = False
            if candidate["rc"] == 0 and reference["rc"] == 0:
                actual = run([str(candidate_exe)], work, env, args.timeout)
                expected = run([str(reference_exe)], work, env, args.timeout)
                save_log(work / "candidate-run", actual)
                save_log(work / "stock-run", expected)
                matches = not actual["timed_out"] and not expected["timed_out"] and expected["rc"] == 0 and all(expected[key] == actual[key] for key in ("rc", "stdout", "stderr"))
        row = assessment(case, candidate, matches)
        row["source"] = case.source
        row["backend"] = case.backend
        row["opt_level"] = case.opt
        metadata["rows"].append(row)
        (out / "report.json").write_text(json.dumps(metadata, indent=2) + "\n")
        print(f"{case.name}: {'PASS' if row['passed'] else 'FAIL'}", flush=True)
    return 0 if all(row["passed"] for row in metadata["rows"]) else 1


if __name__ == "__main__":
    sys.exit(main())
