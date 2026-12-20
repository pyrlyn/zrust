"""Checked single-file launches on Apple Silicon. See docs/MIR_RUN.md for the timing boundaries."""
import argparse
import collections
import csv
import ctypes
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import statistics
import subprocess
import tempfile
import time

import backend_audit
from bench_cargo import create_output
from bench_cold import order, passes
from mir_common import BIN, FIXTURES, PROFILE, ROOT, RUNNER, RUSTC, environment, events

MODES = ["stock", "strict", "interp", "tiered"]
CASES = {"short": (42, 43), "compute": (74, 107)}
THRESHOLD = 32
MIN_IDLE = 75
DURING_IDLE = 70
# mach/host_info.h and mach/machine.h in the macOS SDK.
HOST_CPU_LOAD_INFO, CPU_STATE_MAX, CPU_STATE_IDLE = 3, 4, 2


def cpu_ticks():
    lib = ctypes.CDLL(None)
    count = ctypes.c_uint(CPU_STATE_MAX)
    ticks = (ctypes.c_uint * CPU_STATE_MAX)()
    host = lib.mach_host_self()
    try:
        if lib.host_statistics(host, HOST_CPU_LOAD_INFO, ticks, ctypes.byref(count)) or count.value != CPU_STATE_MAX:
            raise RuntimeError("cannot read host CPU ticks")
        return list(ticks)
    finally:
        lib.mach_port_deallocate(ctypes.c_uint.in_dll(lib, "mach_task_self_"), host)


def idle(start):
    delta = [(b - a) % 2**32 for a, b in zip(start, cpu_ticks())]
    # Two reads can see the same kernel snapshot. Such a window cannot qualify.
    return round(100 * delta[CPU_STATE_IDLE] / sum(delta), 2) if sum(delta) else 0


def invoke(argv, root, env, expected):
    # wait4 isolates each command's peak. Reading files after exit avoids a
    # pipe-buffer deadlock when rustc prints a long diagnostic.
    with tempfile.TemporaryFile() as out, tempfile.TemporaryFile() as err:
        start = time.perf_counter_ns()
        with subprocess.Popen(argv, cwd=root, env=env, stdout=out, stderr=err) as process:
            _, status, usage = os.wait4(process.pid, 0)
            process.returncode = os.waitstatus_to_exitcode(status)
        out.seek(0)
        if process.returncode != expected or out.read():
            err.seek(0)
            raise RuntimeError(f"{argv}: expected {expected} and empty stdout, got {process.returncode}\n"
                               + err.read().decode())
        end = time.perf_counter_ns()
        err.seek(0)
        return start, end, usage.ru_maxrss, err.read().decode()


def sample(root, case, mode, scenario):
    source = root / "app.rs"
    expected = CASES[case][scenario == "edit"]
    if scenario == "edit":
        original = source.read_text()
        if original.count("x + 17") != 1:
            raise RuntimeError("body edit no longer applies")
        source.write_text(original.replace("x + 17", "x + 18"))
    if scenario == "scaled":
        expected = 138
        source.write_text(source.read_text().replace("20001", "220001"))
    env = environment()
    row = dict(case=case, mode=mode, scenario=scenario, status=expected)
    probe = scenario == "phases"
    if probe:
        # Keep profiler and shell startup out of latency samples.
        wrapper = root / "profile"
        wrapper.write_text(f'#!/bin/sh\nexec "{RUSTC}" -Ztime-passes "$@"\n')
        wrapper.chmod(0o700)
        env["ZRUST_RUSTC"] = str(wrapper)

    if mode in ("stock", "strict"):
        argv = [env["ZRUST_RUSTC"]]
        if mode == "strict":
            env["ZRUST_BACKEND"] = "zjit-debug"
            argv = [BIN / "zrust", "rustc", f"-Clinker={BIN}/zrust-jit-ld"]
        if scenario != "ready":
            cmd = [*argv, *PROFILE, "-Cincremental=inc", source, "-o", "app"]
            start, built, rss, log = invoke(cmd, root, env, 0)
        if scenario == "scaled":
            # Exclude first-launch costs for the longer twin just as for the ready control.
            invoke(["./app"], root, env, expected)
        launch, end, peak, output = invoke(["./app"], root, env, expected)
        if output:
            raise RuntimeError(output)
        row.update(launch_ns=end - launch, run_rss=peak)
        if scenario == "ready":
            return dict(row, total_ns=end - launch, max_rss=peak)
        row.update(build_ns=built - start, build_rss=rss, max_rss=max(rss, peak))
        if mode == "strict":
            audit = backend_audit.read(log.splitlines())
            if not audit or not all(map(backend_audit.native_invocation, audit)):
                raise RuntimeError(f"expected strict native work: {log}")
            if not (root / "app.jit/manifest").is_file():
                raise RuntimeError("missing strict launcher manifest")
            row["strict_units"] = sum(x["units"] for x in audit)
        row["incremental_bytes"] = sum(f.stat().st_size for f in (root / "inc").rglob("*") if f.is_file())
    else:
        argv = [RUNNER, "--trace", f"--threshold={THRESHOLD}"]
        if mode == "interp":
            argv.append("--no-jit")
        start, end, peak, log = invoke([*argv, source], root, env, expected)
        e = dict(events(log))
        native = 20001 - THRESHOLD if case == "compute" and mode == "tiered" else 0
        if (e["result"]["status"] != expected or e["result"]["native_calls"] != native or
                ("native_return" in e) != bool(native) or ("jit_attempt" in e) != bool(native)
                or backend_audit.read(log.splitlines())):
            raise RuntimeError(log)
        done = e["frontend_done"]
        def ns(key):
            return e[key]["ns"]

        runner_rss = int(re.search(r"^mir_memory runner_rss=(\d+)$", log, re.M)[1])
        row.update(frontend_ns=done["ns"] - done["export_ns"], export_ns=done["export_ns"],
                   decode_ns=ns("prepared") - done["ns"], start_ns=ns("first_step") - ns("prepared"),
                   first_step_ns=ns("first_step"), execution_ns=ns("result") - ns("first_step"),
                   native_calls=native, runner_rss=runner_rss, run_rss=peak, rustc_rss=done["rustc_rss"],
                   max_rss=max(peak, done["rustc_rss"]))
        if native:
            if e["native_return"]["entry"] != THRESHOLD + 1:
                raise RuntimeError(log)
            row.update(jit_ns=ns("jit_done") - ns("jit_attempt"), pause_ns=ns("steady") - ns("jit_attempt"))
        if case == "compute":
            row.update(steady_ns=ns("result") - ns("steady"))
    if probe:
        phases = passes(log)
        if not phases["total"]:
            raise RuntimeError("missing rustc phase totals: " + log)
        row.update({f"pass_{k}_ns": round(v * 1e9) for k, v in phases.items()})
    if scenario == "scaled":
        return row
    return dict(row, total_ns=end - start)


def group(case, number):
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        for mode in MODES:
            root = Path(tmp) / mode
            root.mkdir()
            (root / "app.rs").write_bytes((FIXTURES / f"{case}.rs").read_bytes())
        scenarios = ["cold", "ready", "prepared", "edit", "phases"]
        if case == "compute":
            scenarios.append("scaled")
        for scenario in scenarios:
            for mode in order(MODES, number):
                if scenario in ("ready", "scaled") and mode not in ("stock", "strict"):
                    continue
                root = Path(tmp) / mode
                if scenario in ("phases", "scaled"):
                    root = root / scenario
                    root.mkdir()
                    (root / "app.rs").write_bytes((FIXTURES / f"{case}.rs").read_bytes())
                row = sample(root, case, mode, scenario)
                if scenario == "scaled":
                    ready = next(r for r in rows if r["scenario"] == "ready" and r["mode"] == mode)
                    row["extra_200k_ns"] = row["launch_ns"] - ready["launch_ns"]
                rows.append(row)
    return rows


def write_csv(path, rows):
    with path.open("w", newline="") as file:
        writer = csv.DictWriter(file, list(dict.fromkeys(k for row in rows for k in row)), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def summarize(rows):
    groups = collections.defaultdict(list)
    for row in rows:
        if row["accepted"]:
            groups[row["case"], row["mode"], row["scenario"]].append(row)
    for (case, mode, scenario), group_rows in groups.items():
        for field in group_rows[0]:
            if field.endswith(("_ns", "_rss")):
                values = [r[field] for r in group_rows]
                yield dict(case=case, mode=mode, scenario=scenario, metric=field, n=len(values),
                           median=statistics.median(values), minimum=min(values), maximum=max(values))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True, help="a new directory under an existing parent only you can write to")
    parser.add_argument("--rounds", type=int, default=8)
    parser.add_argument("--continue-from", type=Path, help="import complete groups from a previous output directory")
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64" or args.rounds < 1:
        parser.error("requires Apple Silicon and positive rounds")
    try:
        out = create_output(args.out)
    except (OSError, argparse.ArgumentTypeError) as error:
        parser.error(str(error))

    def read(*cmd):
        return subprocess.check_output(cmd, text=True, cwd=ROOT).strip()

    info = dict(commit=read("git", "rev-parse", "HEAD"), rustc=read(RUSTC, "-vV"),
                cargo=read(Path(RUSTC).with_name("cargo"), "-V"), zig=read("zig", "version"),
                host=read("sw_vers"), cpu=read("sysctl", "-n", "machdep.cpu.brand_string"),
                cpus=os.cpu_count(), min_idle=MIN_IDLE, during_idle=DURING_IDLE, profile=PROFILE, threshold=THRESHOLD,
                sha256={str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in
                        [RUNNER, BIN / "zrust", BIN / "zrust-codegen", BIN / "zrust-jit", BIN.parent / "lib/libzrust_shim.dylib",
                         ROOT / "build.zig.zon", *(FIXTURES / f"{c}.rs" for c in CASES)]})
    rows, windows = [], []
    if previous := args.continue_from:
        old = json.loads((previous / "host.json").read_text())
        if any(old.get(k) != v for k, v in info.items() if k != "commit"):
            parser.error("host, settings, fixtures or binary digests changed")
        info["continued_from"] = old["commit"]
        for name, dest in (("windows", windows), ("raw", rows)):
            with (previous / f"{name}.csv").open() as file:
                for row in csv.DictReader(file):
                    dest.append({k: v if k in ("mode", "case", "scenario") else
                                 float(v) if k in ("pre_idle", "idle") else int(v)
                                 for k, v in row.items() if v})
    (out / "host.json").write_text(json.dumps(info, indent=2) + "\n")
    for number in range(args.rounds):
        for case in order(list(CASES), number):
            if any(r["accepted"] and r["round"] == number and r["case"] == case for r in rows):
                continue
            deadline = time.monotonic() + 900
            while True:
                if time.monotonic() > deadline:
                    raise RuntimeError("host busy, partial results retained")
                before = cpu_ticks()
                time.sleep(1)
                pre = idle(before)
                window = dict(index=len(windows), case=case, round=number, pre_idle=pre)
                windows.append(window)
                if pre >= MIN_IDLE:
                    start = cpu_ticks()
                    batch = group(case, number)
                    during = idle(start)
                    window.update(idle=during, accepted=int(during >= DURING_IDLE))
                    rows.extend(dict(window, **r) for r in batch)
                    write_csv(out / "raw.csv", rows)
                    print(window, flush=True)
                write_csv(out / "windows.csv", windows)
                if window.get("accepted"):
                    break
    write_csv(out / "raw.csv", rows)
    write_csv(out / "windows.csv", windows)
    write_csv(out / "summary.csv", list(summarize(rows)))


if __name__ == "__main__":
    main()
