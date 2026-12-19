"""Run a paired benchmark when no other build is active. Keep all attempts, including interruptions."""
import csv
import importlib
import os
from pathlib import Path
import subprocess
import sys
import threading
import time

COMPILERS = {"rustc", "cargo", "zig", "clang", "clang++", "swift-frontend", "xcodebuild",
             "zrust-codegen", "javac", "cc1", "ld", "lld", "ninja", "cmake"}
# File system events and on-access scanning are costs of writing the artifacts.
# Record them separately and include them in the preflight check.
FILE_SERVICES = {"com.avast.daemon", "com.avast.Antivirus.EndpointSecurity", "fseventsd"}


def activity(lines, root):
    processes = {}
    for line in lines:
        pid, parent, cpu, command = line.split(maxsplit=3)
        processes[int(pid)] = int(parent), float(cpu), os.path.basename(command).strip("()")
    ours = {root}
    while True:
        children = {pid for pid, (parent, _, _) in processes.items() if parent in ours}
        if children <= ours:
            break
        ours.update(children)
    other = [(cpu, name) for pid, (_, cpu, name) in processes.items() if pid not in ours]
    work = [cpu for cpu, name in other if name not in FILE_SERVICES]
    files = sum(cpu for cpu, name in other if name in FILE_SERVICES)
    compilers = sum(cpu for cpu, name in other if name in COMPILERS)
    return round(sum(work), 1), round(max(work, default=0), 1), round(files, 1), round(compilers, 1)


def sample():
    data = subprocess.check_output(["ps", "-Ao", "pid=,ppid=,pcpu=,comm="], text=True)
    return activity(data.splitlines(), os.getpid())


def wait_for_quiet():
    streak = 0
    while streak < 5:
        total, peak, files, compilers = sample()
        streak = streak + 1 if total + files < 350 and peak < 90 and compilers < 10 else 0
        if streak < 5:
            time.sleep(1)


def interrupted(samples):
    if not samples:
        raise RuntimeError("no load measurements")
    previous = False
    for _, total, peak, _, compilers in samples:
        if compilers >= 10:
            return "other compiler"
        busy = total > 400 or peak > 100
        if busy and previous:
            return "sustained load"
        previous = busy
    return ""


def pairs(out, count):
    attempt = 1
    with (out / "load.csv").open("x") as log, (out / "pairs.csv").open("x") as decisions:
        cpu = csv.writer(log, lineterminator="\n")
        result = csv.writer(decisions, lineterminator="\n")
        cpu.writerow(["round", "unix_s", "outside_pct", "largest_pct", "files_pct", "compiler_pct"])
        result.writerow(["round", "kept", "reason"])
        while len(pairs.kept) < count:
            print("Waiting for quiet before pair", attempt, flush=True)
            wait_for_quiet()
            samples = []
            stop = threading.Event()

            def monitor():
                while not stop.is_set():
                    samples.append((round(time.time(), 3), *sample()))
                    stop.wait(1)

            observer = threading.Thread(target=monitor)
            observer.start()
            try:
                yield attempt
            finally:
                stop.set()
                observer.join()
            if (not samples or time.time() - samples[-1][0] > 3
                    or any(b[0] - a[0] > 3 for a, b in zip(samples, samples[1:]))):
                raise RuntimeError("lost load monitor")
            reason = interrupted(samples)
            cpu.writerows((attempt, *row) for row in samples)
            result.writerow([attempt, int(not reason), reason])
            log.flush()
            decisions.flush()
            if reason:
                print("Rejecting both arms", attempt, reason, flush=True)
                attempt += 2  # keep the same AB/BA order on the retry
            else:
                pairs.kept.add(attempt)
                attempt += 1


if __name__ == "__main__":
    import fcntl

    if len(sys.argv) < 2 or sys.argv[1] not in ("bench_answer", "bench_body"):
        raise SystemExit("usage: bench_quiet.py (bench_answer|bench_body) [benchmark options]")
    sys.path.insert(0, str(Path("scripts").resolve()))
    benchmark = importlib.import_module(sys.argv.pop(1))
    pairs.kept = set()
    # Serialize runs that use this monitor, including ones in other worktrees.
    with open(__file__) as gate:
        fcntl.flock(gate, fcntl.LOCK_EX)
        wait_for_quiet()
        benchmark.main(pairs=pairs)
