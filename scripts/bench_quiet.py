"""Monitor all three arms as a unit. Keep interruptions and repeat their order."""
import csv
import os
import re
from pathlib import Path
import subprocess
import threading
import time

COMPILERS = {"rustc", "cargo", "zig", "clang", "clang++", "swift-frontend", "xcodebuild",
             "zrust-codegen", "zrust-rustc", "zrust-jit", "swift-build", "ld64", "javac", "cc1", "ld", "lld", "ninja", "cmake"}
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
    compilers = sum(cpu for cpu, name in other if name in COMPILERS or re.fullmatch(r"clang(?:\+\+)?-\d+", name))
    return round(sum(work), 1), round(max(work, default=0), 1), round(files, 1), round(compilers, 1)


def sample():
    data = subprocess.check_output(["ps", "-Ao", "pid=,ppid=,pcpu=,comm="], text=True)
    return activity(data.splitlines(), os.getpid())


def wait_for_quiet():
    streak = 0
    while streak < 5:
        start = time.monotonic()
        total, peak, files, compilers = sample()
        if time.monotonic() - start > 0.5 or os.getloadavg()[0] > 22:
            streak = 0
            time.sleep(2)
            continue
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


def triples(out, count, kept):
    attempt = 1
    with (out / "load.csv").open("x") as log, (out / "decisions.csv").open("x") as decisions:
        cpu = csv.writer(log, lineterminator="\n")
        result = csv.writer(decisions, lineterminator="\n")
        cpu.writerow(["attempt", "unix_s", "outside_pct", "largest_pct", "files_pct", "compiler_pct"])
        result.writerow(["attempt", "kept", "reason"])
        while len(kept) < count:
            print("Waiting for quiet before triple", attempt, flush=True)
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
                reason = "monitor gap"
            else:
                reason = interrupted(samples)
            cpu.writerows((attempt, *row) for row in samples)
            result.writerow([attempt, int(not reason), reason])
            log.flush()
            decisions.flush()
            if reason:
                print("Rejecting triple", attempt, reason, flush=True)
            else:
                kept.add(attempt)
            attempt += 1
