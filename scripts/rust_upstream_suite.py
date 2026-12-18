#!/usr/bin/env python3
"""Pinned, reviewed standalone Rust UI smoke tests against stock and ZRust.

This is not rustc's compiletest harness. Unreviewed UI sources are inventory-only,
not executed. Keep independently reviewed Git blob IDs, SHA-256 digests and test modes in
rust_upstream_manifest.json; unsupported directives fail closed as SKIP.
"""
from __future__ import annotations

import argparse
import collections
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import signal
import subprocess
import sys
import time

import backend_audit
import zjit_coverage

REPO = Path(__file__).resolve().parents[1]
MANIFEST = Path(__file__).with_name("rust_upstream_manifest.json")
UPSTREAM = "https://github.com/rust-lang/rust.git"
MODES = {"run-pass", "run-fail", "check-pass", "build-pass", "compile-fail"}
MARKER = "zrust-reviewed-upstream-v1"
HEX40 = re.compile(r"[0-9a-f]{40}\Z")
HEX64 = re.compile(r"[0-9a-f]{64}\Z")
EDITION = re.compile(r"edition:\s*(2015|2018|2021|2024)")
# What they ask for holds on every host the runner supports, and `reference` only names a rule of the language.
INERT = re.compile(r"needs-unwind|needs-threads|needs-subprocess|reference:.*")


def edition(text):
    """The edition a source asks for, the default of rustc and of compiletest otherwise."""
    found = [m[1] for line in text.splitlines() if line.strip().startswith("//@")
             for m in [EDITION.fullmatch(line.strip()[3:].strip())] if m]
    return found[0] if found else "2015"


def load_manifest():
    data = json.loads(MANIFEST.read_text())
    if not HEX40.fullmatch(data["revision"]) or not re.fullmatch(r"nightly-\d{4}-\d{2}-\d{2}", data["nightly"]):
        raise ValueError("invalid upstream pin")
    seen = set()
    for case in data["cases"]:
        path = case["path"]
        parts = PurePosixPath(path).parts
        if (not path.startswith("tests/ui/") or not path.endswith(".rs") or
                not re.fullmatch(r"[A-Za-z0-9_./-]+", path) or ".." in parts or path in seen or
                case["mode"] not in MODES or not HEX40.fullmatch(case["blob"]) or
                not HEX64.fullmatch(case.get("sha256", ""))):
            raise ValueError(f"invalid or duplicate reviewed case: {path}")
        if case["mode"] in {"run-fail", "compile-fail"} and not case.get("pattern"):
            raise ValueError(f"negative case lacks expected diagnostic: {path}")
        if "debug_info" in case and not isinstance(case["debug_info"], bool):
            raise ValueError(f"invalid reviewed debug flag: {path}")
        seen.add(path)
    return data


def clean_env(backend=None):
    excluded = {"RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS", "RUSTC", "RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER",
                "RUSTC_BOOTSTRAP", "RUST_BACKTRACE", "RUST_LIB_BACKTRACE", "RUST_TEST_THREADS", "MALLOC_CONF"}
    env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_") and k not in excluded}
    env.update(RUST_BACKTRACE="0", CARGO_INCREMENTAL="0")
    if backend:
        env.update(ZRUST_BACKEND=backend, ZRUST_BACKEND_AUDIT="1", ZRUST_ZJIT_VERBOSE="2", ZRUST_CODEGEN_THREADS="1")
    return env


def nearest_existing(path):
    while not path.exists():
        path = path.parent
    return path


def resource_reason(paths, min_free_gib, max_load):
    if any(load >= max_load for load in os.getloadavg()[:2]):
        return f"host load {os.getloadavg()[:2]} exceeds guard {max_load}"
    for path in paths:
        free = shutil.disk_usage(nearest_existing(path)).free / (1024**3)
        if free < min_free_gib:
            return f"free space {free:.1f} GiB below guard {min_free_gib} at {path}"
    return None


def execute(command, cwd, env, timeout, input_text=None):
    """Low-priority serial execution; kill only this command's own process group on timeout."""
    started = time.monotonic()
    process = subprocess.Popen(["nice", "-n", "15", *map(str, command)], cwd=cwd, env=env,
                               stdin=subprocess.PIPE if input_text is not None else subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
    try:
        stdout, stderr = process.communicate(input_text.encode() if input_text is not None else None, timeout=timeout)
        timed_out = False
    except subprocess.TimeoutExpired:
        try:
            os.killpg(process.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        stdout, stderr = process.communicate()
        timed_out = True
    return {"rc": process.returncode, "stdout": stdout, "stderr": stderr,
            "seconds": time.monotonic() - started, "timed_out": timed_out}


def checked(command, cwd, timeout=120, input_text=None):
    result = execute(command, cwd, clean_env(), timeout, input_text)
    if result["rc"] != 0 or result["timed_out"]:
        raise RuntimeError(f"command failed: {command[0]} {command[1] if len(command)>1 else ''}: "
                           f"{result['stderr'].decode(errors='replace')[-2000:]}")
    return result["stdout"].decode().strip()


def git(root, *args, input_text=None, timeout=120):
    return checked(["git", "-c", "protocol.file.allow=never", "-c", "core.hooksPath=/dev/null", "-c", "core.fsmonitor=false", *args], root, timeout, input_text)


def prepare_checkout(root, manifest):
    revision = manifest["revision"]
    # Fetch only commit/tree history, then the individual already-reviewed blobs.
    # No submodules, hooks from upstream, recursive checkout, existing user clone, or mutation of unrelated caches.
    if not root.exists():
        root.mkdir(parents=True, exist_ok=False)
        git(root, "init", "--quiet")
        git(root, "remote", "add", "origin", UPSTREAM)
        git(root, "config", "remote.origin.promisor", "true")
        git(root, "config", "remote.origin.partialclonefilter", "blob:none")
        git(root, "fetch", "--depth=1", "--filter=blob:none", "--no-tags", "origin", revision, timeout=300)
        if git(root, "rev-parse", "FETCH_HEAD") != revision:
            raise RuntimeError("upstream fetch returned a different commit")
        git(root, "sparse-checkout", "init", "--no-cone")
        paths = "".join("/" + case["path"] + "\n" for case in manifest["cases"])
        git(root, "sparse-checkout", "set", "--no-cone", "--stdin", input_text=paths)
        git(root, "checkout", "--detach", revision, timeout=300)
        (root / ".git" / MARKER).write_text(revision + "\n")
    marker = root / ".git" / MARKER
    if not marker.is_file() or marker.read_text().strip() != revision:
        raise ValueError("checkout is not an owned, pinned runner checkout; use a new directory")
    if git(root, "rev-parse", "HEAD") != revision or git(root, "remote", "get-url", "origin") != UPSTREAM:
        raise ValueError("checkout pin or origin does not match")
    if git(root, "status", "--porcelain", "--untracked-files=all"):
        raise ValueError("checkout is dirty; refusing to use or modify it")
    return root


def verify_case(root, case):
    path = root / case["path"]
    if not path.is_file() or path.is_symlink() or not path.resolve().is_relative_to(root.resolve()):
        raise ValueError(f"missing or unsafe reviewed source: {case['path']}")
    raw = path.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    if digest != case["sha256"]:
        raise ValueError(f"reviewed source hash mismatch: {case['path']}")
    return path, raw.decode()


def unsupported_directive(text, case):
    """Only explicitly checked standalone compiletest directives are supported."""
    saw_debug = False
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith("//@"):
            continue
        directive = line[3:].strip()
        if directive == case["mode"] or INERT.fullmatch(directive) or EDITION.fullmatch(directive):
            continue
        if re.fullmatch(r"compile-flags:\s*-g", directive) and case.get("debug_info") is True and not saw_debug:
            saw_debug = True
            continue
        if case["mode"] == "run-fail" and directive.startswith("error-pattern:") and directive.split(":",1)[1].strip() == case["pattern"]:
            continue
        return f"unsupported compiletest directive: {directive}"
    if case.get("debug_info") is True and not saw_debug:
        return "missing reviewed -g compile directive"
    if case["mode"] == "compile-fail":
        if not re.search(r"//~(?:\^+)?\s+ERROR\s+" + re.escape(case["pattern"]), text):
            return "missing reviewed inline error annotation"
    elif not any(line.strip() == f"//@ {case['mode']}" for line in text.splitlines()):
        return "missing explicit reviewed test mode"
    return None


def diagnostic_errors(stderr):
    errors = []
    for line in stderr.decode(errors="replace").splitlines():
        if not line.startswith("{"):
            continue
        try:
            row = json.loads(line)
        except ValueError:
            continue
        if row.get("level") == "error" and not row.get("message", "").startswith("aborting due to"):
            code = row.get("code") or {}
            errors.append((code.get("code"), row.get("message", "")))
    return errors


def compiled_expected(case, build):
    if build["timed_out"]:
        return False
    if case["mode"] == "compile-fail":
        errors = diagnostic_errors(build["stderr"])
        return build["rc"] > 0 and any(case["pattern"] in message for _, message in errors) and not any(
            "internal compiler error" in message.lower() for _, message in errors)
    return build["rc"] == 0


def runtime_expected(case, run):
    if case["mode"] not in {"run-pass", "run-fail"}:
        return run is None
    if run is None or run["timed_out"]:
        return False
    if case["mode"] == "run-pass":
        return run["rc"] == 0
    return run["rc"] > 0 and case["pattern"].encode() in run["stdout"] + run["stderr"]


def audit_text(stderr):
    # rustc's JSON error mode can wrap a shim error with its multiline provider
    # log in `message`. Use that once, never `rendered` (which duplicates it).
    lines = []
    for line in stderr.decode(errors="replace").splitlines():
        if line.startswith("{"):
            try:
                row = json.loads(line)
            except ValueError:
                lines.append(line)
                continue
            message = row.get("message", "")
            if isinstance(message, str) and message.startswith("zrust:"):
                lines.extend(message.splitlines())
        else:
            lines.append(line)
    return "\n".join(lines)


def accounting(case, backend, build):
    # A frontend-only result never proves native codegen, even if it passes.
    text = audit_text(build["stderr"])
    try:
        entries = backend_audit.read(text.splitlines())
        totals = backend_audit.summarize(entries)
    except ValueError:
        return "unaccounted", None, False
    if case["mode"] in {"check-pass", "compile-fail"}:
        return ("frontend-only", totals, not entries)
    if len(entries) != 1 or build["timed_out"]:
        return "unaccounted", totals, False
    e = entries[0]
    # LLVM may have written helpers for another unit before the refusal. It must not have compiled one.
    if (backend == "zjit" and build["rc"] != 0 and e["success"] == 0 and e["units"] > 0 and
            e["llvm_compile"] == e["cache"] == 0 and "not supported by zjit" in text):
        return "strict-refused", totals, True
    if (build["rc"] != 0 or e["success"] != 1 or e["units"] <= 0 or e["cache"] != 0 or
            e["native"] + e["llvm_compile"] != e["units"]):
        return "unaccounted", totals, False
    if e["llvm_compile"]:
        try:
            refusal = zjit_coverage.summarize(zjit_coverage.read(text.splitlines(), True), 25, [])
        except ValueError:
            return "unaccounted", totals, False
        if (backend == "zjit" or refusal["llvm"] != e["llvm_compile"] or refusal["incomplete_refusal_units"] or refusal["orphan_details"]):
            return "unaccounted", totals, False
        return ("mixed" if e["native"] else "llvm-only"), totals, True
    if backend_audit.native_invocation(e):
        return "native", totals, True
    return "native-cgu-llvm-services", totals, True


def case_flags(case, source, output):
    flags = [str(source), f"--edition={case.get('edition', '2015')}", "-Ccodegen-units=1", "-Copt-level=0", "--error-format=json"]
    if case.get("debug_info") is True:
        flags.append("-g")
    if case["mode"] in {"check-pass", "compile-fail"}:
        flags += ["--emit=metadata"]
    return [*flags, "-o", str(output)]


def save_log(work, name, result):
    for stream in ("stdout", "stderr"):
        (work / f"{name}.{stream}").write_bytes(result[stream])


def run_case(case, source, work, command, backend, timeout):
    work.mkdir(parents=True, exist_ok=False)
    output = work / "output"
    build = execute([*command, *case_flags(case, source, output)], work, clean_env(backend), timeout)
    save_log(work, "build", build)
    run = None
    if compiled_expected(case, build) and case["mode"] in {"run-pass", "run-fail"}:
        run = execute([str(output)], work, clean_env(), timeout)
        save_log(work, "run", run)
    return build, run


def without_thread_ids(stderr):
    """A panic message has the number the system gave the thread, which is another one in every run."""
    return re.sub(rb"(?m)^(thread '.*') \(\d+\) (?=panicked at )", rb"\1 ", stderr)


def compare(case, stock, candidate, backend):
    stock_build, stock_run = stock
    build, run = candidate
    provider, audit, audit_ok = accounting(case, backend, build)
    semantic = compiled_expected(case, build) and runtime_expected(case, run)
    if semantic and case["mode"] == "compile-fail":
        semantic = diagnostic_errors(stock_build["stderr"]) == diagnostic_errors(build["stderr"])
    if semantic and case["mode"] == "run-pass":
        semantic = (all(stock_run[key] == run[key] for key in ("rc", "stdout")) and
                    without_thread_ids(stock_run["stderr"]) == without_thread_ids(run["stderr"]))
    # Panics can include implementation-specific paths; the reviewed expected message and
    # genuine nonzero exit are required independently from stock's identical test contract.
    reason = "ok" if semantic and audit_ok else ("native capability refused" if provider == "strict-refused" else
             "missing/invalid provider accounting" if not audit_ok else "semantic mismatch or compile/runtime failure")
    return {"status": "PASS" if semantic and audit_ok else "FAIL", "provider": provider,
            "reason": reason, "audit": audit, "build_rc": build["rc"], "build_seconds": build["seconds"],
            "run_rc": run["rc"] if run else None, "run_seconds": run["seconds"] if run else None}


def skip(reason):
    return {"status": "SKIP", "provider": "not-run", "reason": reason}


def summarize(rows, backends):
    return {name: {"status": dict(collections.Counter(row[name]["status"] for row in rows)),
                   "pass_by_provider": dict(collections.Counter(row[name]["provider"] for row in rows if row[name]["status"] == "PASS"))}
            for name in backends}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="new/owned isolated sparse upstream checkout")
    parser.add_argument("--out", type=Path, required=True, help="new report directory; never overwrite")
    parser.add_argument("--suite", choices=("smoke", "reviewed", "all-inventory"), default="smoke")
    parser.add_argument("--mode", choices=("both", "auto", "strict"), default="both")
    parser.add_argument("--timeout", type=int, default=60, help="per compile/run timeout, seconds")
    parser.add_argument("--min-free-gib", type=float, default=25)
    parser.add_argument("--max-load", type=float, default=20)
    args = parser.parse_args()
    if os.name != "posix" or args.timeout < 1 or args.min_free_gib <= 0 or args.max_load <= 0:
        parser.error("runner requires POSIX and positive timeout/resource guards")
    manifest = load_manifest()
    checkout, out = args.checkout.expanduser().resolve(), args.out.expanduser().resolve()
    if checkout == out or checkout.is_relative_to(out) or out.is_relative_to(checkout):
        parser.error("checkout and output must be distinct non-nested paths")
    if out.exists():
        parser.error("output path already exists; choose a new directory")
    reason = resource_reason((checkout, out), args.min_free_gib, args.max_load)
    if reason:
        parser.error(reason)
    driver = REPO / "zig-out/bin/zrust"
    if not driver.is_file():
        parser.error("build the local ZRust checkout first")
    stock = ["rustup", "run", manifest["nightly"], "rustc"]
    version = checked([*stock, "-vV"], REPO)
    if f"commit-hash: {manifest['revision']}" not in version.splitlines():
        parser.error("stock toolchain commit is not the reviewed source revision")
    prepare_checkout(checkout, manifest)
    out.mkdir(parents=True, exist_ok=False)
    selected = [case for case in manifest["cases"] if args.suite != "smoke" or case.get("smoke")]
    backends = ["auto", "zjit"] if args.mode == "both" else ["zjit" if args.mode == "strict" else "auto"]
    installed = [driver, driver.with_name("zrust-codegen"), *sorted((REPO / "zig-out/lib").glob("*zrust*"))]
    report = {"schema": 1, "upstream_url": UPSTREAM, "upstream_revision": manifest["revision"],
              "stock_version": version, "zrust_revision": git(REPO, "rev-parse", "HEAD"),
              "installed_sha256": {str(p.relative_to(REPO)): hashlib.sha256(p.read_bytes()).hexdigest() for p in installed if p.is_file()},
              "suite": args.suite, "mode": args.mode, "scope": "reviewed standalone UI cases, not compiletest/full Rust compatibility",
              "selected_cases": len(selected), "rows": [], "inventory": None}
    for index, case in enumerate(selected):
        row = {"path": case["path"], "mode": case["mode"], "blob": case["blob"]}
        reason = resource_reason((checkout, out), args.min_free_gib, args.max_load)
        if reason is None:
            source, source_text = verify_case(checkout, case)
            case = {**case, "edition": edition(source_text)}
            reason = unsupported_directive(source_text, case)
        if reason:
            row.update({key: skip(reason) for key in ("stock", *backends)})
        else:
            work = out / f"{index:03d}-{source.stem}"
            stock_result = run_case(case, source, work / "stock", stock, None, args.timeout)
            stock_pass = compiled_expected(case, stock_result[0]) and runtime_expected(case, stock_result[1])
            row["stock"] = {"status": "PASS" if stock_pass else "FAIL", "provider": "reference", "reason": "ok" if stock_pass else "stock oracle failed"}
            for backend in backends:
                reason = resource_reason((checkout, out), args.min_free_gib, args.max_load)
                if not stock_pass or reason:
                    row[backend] = skip(reason or "stock oracle failed")
                    continue
                candidate = run_case(case, source, work / backend, [driver, "rustc"], backend, args.timeout)
                row[backend] = compare(case, stock_result, candidate, backend)
        report["rows"].append(row)
        with (out / "results.jsonl").open("a") as file:
            file.write(json.dumps(row) + "\n")
        print(case["path"], *(f"{key}={row[key]['status']}/{row[key]['provider']}" for key in ("stock", *backends)), flush=True)
    if args.suite == "all-inventory":
        paths = git(checkout, "ls-tree", "-r", "--name-only", "HEAD", "tests/ui").splitlines()
        reviewed = {case["path"] for case in selected}
        ui_sources = {path for path in paths if path.endswith(".rs")}
        if not reviewed <= ui_sources:
            raise ValueError("reviewed manifest contains a source not in the pinned tree")
        unknown = sorted(ui_sources - reviewed)
        # Source-file inventory only. Auxiliary modules/revisions are not test counts.
        (out / "unreviewed-ui-sources.jsonl").write_text("".join(json.dumps({"path": p, "status": "SKIP", "reason": "unreviewed source; not executed"}) + "\n" for p in unknown))
        report["inventory"] = {"ui_rs_source_files": len(ui_sources), "unreviewed_source_files": len(unknown),
                               "not_a_test_count": True, "unreviewed_executed": 0}
    report["summary"] = summarize(report["rows"], ["stock", *backends])
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report["summary"], indent=2))
    return int(any(row[key]["status"] != "PASS" for row in report["rows"] for key in ("stock", *backends)))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, RuntimeError, OSError) as error:
        print(f"rust-upstream-suite: {error}", file=sys.stderr)
        sys.exit(2)
