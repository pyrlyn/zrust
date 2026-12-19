"""Compare settings of processor slots on strict debug builds of rust-analyzer, through a checked LSP answer.

A variant is a ZRust installation with Cargo's `-j` and environment variables of its own. Each round starts every
variant in a fresh copy of the sources with an empty target; the variants take turns and swap places every round.
After the cold build come a build without changes, a body edit and an API edit in the same target. A row does not
start while another build runs on the machine, and records any that appeared during it. See docs/perf/t59/results.md.
"""
import argparse
import csv
import json
import os
from pathlib import Path
import re
import resource
import shutil
import statistics
import subprocess
import threading
import time

import bench_cold
import bench_lsp

STEPS = ("cold", "noop", "body", "api")
# What another session's build or benchmark looks like. An idle editor server is not one.
BUILD_TOOLS = re.compile(r"(^|/)(rustc|cargo|zig|zrust-codegen|zrust-jit|zrust-rustc|clang|ld|ld64|swift-frontend|xcodebuild)$")
BENCH = re.compile(r"python3?\s.*(bench_|zbmk|single_harness)")
# The owner's work that no row may share: what it builds, the editor servers it measures, and anything of its own that
# keeps a processor busy. A benchmark of its that only waits for a quiet machine is none of these.
OWNER_WORK = re.compile(r"(^|/)(rust-analyzer|vim)$")
OWNER_BUSY_PERCENT = 20
# In place of zrust-codegen in a traced build: when each crate's code generator ran, on how many threads, for how long.
CODEGEN_TRACE = """#!/bin/sh
log="$LIVE/codegen.$$"
perl -MTime::HiRes=time -e 'printf "start %.4f\\n", time' > "$log"
printf 'args %s\\n' "$*" >> "$log"
/usr/bin/time -p -a -o "$log" "$0.real" "$@"
status=$?
perl -MTime::HiRes=time -e 'printf "end %.4f\\n", time' >> "$log"
exit $status
"""


def parse_variant(text):
    """`name=installation[:jobs][,NAME=value...]`, where the installation is `base` or `candidate`."""
    name, _, rest = text.partition("=")
    head, *settings = rest.split(",")
    install, _, jobs = head.partition(":")
    if not re.fullmatch(r"[a-z0-9][a-z0-9_.]*", name or "") or install not in ("base", "candidate"):
        raise ValueError(f"variant `{text}`: want name=base|candidate[:jobs][,NAME=value...]")
    env = {}
    for setting in settings:
        key, sep, value = setting.partition("=")
        if not sep or not re.fullmatch(r"(ZRUST|CARGO)_[A-Z0-9_]+", key):
            raise ValueError(f"variant `{text}`: `{setting}` is not NAME=value with a ZRUST_ or CARGO_ name")
        env[key] = value
    if jobs and not (jobs.isdigit() and int(jobs) > 0):
        raise ValueError(f"variant `{text}`: jobs must be a positive count")
    if name in ("nightly", "current", "jit", "native", "base", "snapshot", "editor"):
        raise ValueError(f"variant `{text}`: `{name}` is a directory of the benchmark")
    return dict(name=name, install=install, jobs=int(jobs) if jobs else 16, env=env)


def variant_config(out, variant):
    """The build command, environment and program of a variant, each in a target of its own under `out/<name>`."""
    cmd, env, _ = bench_lsp.config(out, "jit" if variant["install"] == "candidate" else "current", native=True)
    cmd = [f"-j{variant['jobs']}" if arg == "-j16" else arg for arg in cmd]
    target = out / variant["name"] / "target"
    env = dict(env, CARGO_TARGET_DIR=str(target), CARGO_BUILD_BUILD_DIR=str(target), **variant["env"])
    return cmd, env, target / "zrust-*" / bench_lsp.TARGET / "debug" / bench_lsp.CONFIG["binary"]


def processes():
    """pid -> (parent, command, arguments) of every process. The command is the first word of the arguments: `ps`
    cuts its own command column to 16 characters, which leaves most paths without the program's name."""
    found = {}
    for line in subprocess.check_output(["ps", "-axo", "pid=,ppid=,pcpu=,args="], text=True).splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            found[int(parts[0])] = (int(parts[1]), parts[3].split(None, 1)[0], parts[3], float(parts[2]))
    return found


def ancestors(table, pid):
    while pid in table and table[pid][0] not in (0, 1, pid):
        pid = table[pid][0]
        yield pid


def foreign(table, own, owner=None):
    """Commands of builds and benchmarks on the machine that are not descendants of `own`. With `owner`, the work of
    another agent's session instead (`OWNER_WORK`): processes below one whose command matches it."""
    found = set()
    # The shell that started this benchmark names it in its arguments.
    above = set(ancestors(table, own))
    for pid, (_, command, args, cpu) in table.items():
        if pid == own or pid in above:
            continue
        if owner:
            if not (BUILD_TOOLS.search(command) or OWNER_WORK.search(command) or cpu >= OWNER_BUSY_PERCENT):
                continue
        elif not (BUILD_TOOLS.search(command) or BENCH.search(args)):
            continue
        line = list(ancestors(table, pid))
        if own in line or (owner and not any(owner.search(table[p][2]) for p in line)):
            continue
        found.add(Path(command).name)
    return sorted(found)


def idle():
    """Percent of the processors idle over one second, as `top` counts it."""
    out = subprocess.check_output(["top", "-l", "2", "-s", "1", "-n", "0"], text=True)
    # "CPU usage: 7.70% user, 7.64% sys, 84.65% idle", split rather than searched, which no long line can slow down.
    values = [part.strip().split("%")[0] for line in out.splitlines() if line.startswith("CPU usage:")
              for part in line.split(",") if part.strip().endswith("% idle")]
    return float(values[-1]) if values else 0.0


def wait_quiet(hold, timeout, owner, min_idle, own=os.getpid()):
    """Seconds waited until the owner's builds stayed away for `hold` seconds and the processors were mostly idle."""
    start = time.monotonic()
    quiet = None
    while time.monotonic() - start < timeout:
        if foreign(processes(), own, owner):
            quiet = None
        elif quiet is None:
            quiet = time.monotonic()
        elif time.monotonic() - quiet >= hold and idle() >= min_idle:
            return round(time.monotonic() - start, 1)
        time.sleep(1)
    raise TimeoutError(f"the machine stayed busy for {timeout} s")


class Watch:
    """Samples the machine once a second while a row runs: every other build, and those of the owner apart."""

    def __init__(self, owner, own=os.getpid()):
        self.own, self.owner, self.seen, self.blocked, self.stop = own, owner, set(), set(), threading.Event()
        self.thread = threading.Thread(target=self.run, daemon=True)

    def run(self):
        # A build without changes ends within a second, so the first sample is taken at once and the last one after
        # the stop: every row has at least one.
        while True:
            table = processes()
            self.seen.update(foreign(table, self.own))
            self.blocked.update(foreign(table, self.own, self.owner))
            if self.stop.wait(1):
                return

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_):
        self.stop.set()
        self.thread.join()


def processor_seconds():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def row(out, variant, step, index, config, owner):
    before = processor_seconds()
    with Watch(owner) as watch:
        found = bench_lsp.sample(out, variant["name"], step, index, config)
    cpu = processor_seconds() - before
    # bench_lsp refuses a rejected probe only in its own `jit` mode; every variant here is a ZRust build named otherwise.
    if found["rejected"]:
        raise RuntimeError(f"{variant['name']} {step} {index}: the driver rejected {found['rejected']} build script probes")
    found.update(variant=variant["name"], jobs=variant["jobs"], settings=" ".join(f"{k}={v}" for k, v in variant["env"].items()),
                 answer=round(found["total"] - found["build"], 3), cpu=round(cpu, 2),
                 parallelism=round(cpu / found["build"], 2), foreign=";".join(sorted(watch.seen)),
                 blocked=";".join(sorted(watch.blocked)))
    return found


def variant_rows(out, variant, index, steps, config, owner, gate):
    """The steps of one variant in one round, in a fresh copy of the sources, each once `gate` found the machine quiet:
    a step after the cold build is as easily disturbed as the cold build."""
    bench_cold.checkout(out, variant["name"])
    for step in steps:
        waited = gate()
        found = row(out, variant, step, index, config, owner)
        found["waited"] = waited
        yield found
    shutil.rmtree(out / variant["name"])


def summarize(rows):
    """Median, fastest, slowest and count by variant and step, over the rows the owner's builds did not share. `others`
    counts the rows among them during which another build ran."""
    groups = {}
    for found in rows:
        if not found["blocked"]:
            groups.setdefault((found["variant"], found["step"]), []).append(found)
    return [dict(variant=variant, step=step, runs=len(group), others=sum(bool(r["foreign"]) for r in group),
                 **{f"{name}_{label}": round(fn(r[name] for r in group), 3) for name in ("build", "answer", "total", "cpu")
                    for label, fn in (("median", statistics.median), ("min", min), ("max", max))})
            for (variant, step), group in sorted(groups.items())]


def codegen_trace(live):
    """One row per code generator process of a traced build: start, end, threads, units, processor seconds."""
    rows = []
    for path in sorted(live.glob("codegen.*")):
        text = path.read_text(errors="replace")
        fields = dict(re.findall(r"^(start|end|user|sys) ([0-9.]+)$", text, re.M))
        args = re.search(r"^args (.*)$", text, re.M)
        if "end" not in fields or not args:
            raise ValueError(f"{path}: incomplete trace")
        words = args[1].split()
        threads = int(words[words.index("--threads") + 1]) if "--threads" in words else 0
        inputs = words[words.index("--in") + 1:words.index("--out")] if "--in" in words and "--out" in words else []
        # rustc names each unit `<crate>-<hash>.<crate>.<hash>-cgu.<n>.rcgu.zrmir`, and crate names have no `-`.
        crate = Path(inputs[0]).name.split("-", 1)[0] if inputs else ""
        rows.append(dict(crate=crate, start=float(fields["start"]), end=float(fields["end"]), threads=threads, units=len(inputs),
                         cpu=float(fields.get("user", 0)) + float(fields.get("sys", 0))))
    origin = min((r["start"] for r in rows), default=0)
    for found in rows:
        found.update(start=round(found["start"] - origin, 3), end=round(found["end"] - origin, 3),
                     busy=round(found["cpu"] / max(found["end"] - found["start"], 1e-3), 2))
    return rows


def trace(out, variant, config):
    """One cold build with every code generator process logged. Its wall time is not compared with the rows."""
    cmd, env, _ = config
    live = out / f"{variant['name']}-trace"
    live.mkdir()
    tools = Path(cmd[0]).parent
    shutil.copytree(tools.parent, live / "installation")
    codegen = live / "installation/bin/zrust-codegen"
    codegen.rename(codegen.with_suffix(".real"))
    codegen.write_text(CODEGEN_TRACE)
    codegen.chmod(0o700)
    root = bench_cold.checkout(out, variant["name"])
    env = dict(env, LIVE=str(live), RUSTC=str(codegen.with_name("zrust-rustc")))
    with (live / "cargo").open("wb") as log:
        subprocess.run([codegen.with_name("zrust"), *cmd[1:], "--timings"], cwd=root, env=env, stdout=log, stderr=log, check=True)
    report = max(root.glob("target/**/cargo-timings/cargo-timing-*.html"))
    shutil.copy(report, live / "timings.html")
    shutil.rmtree(root)
    return codegen_trace(live)


def write(path, rows):
    if rows:
        with path.open("w") as stream:
            writer = csv.DictWriter(stream, fieldnames=list(dict.fromkeys(k for r in rows for k in r)), lineterminator="\n")
            writer.writeheader()
            writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="a clean rust-analyzer at the pinned commit")
    parser.add_argument("--base", type=Path, required=True, help="the ZRust installation the variants name `base`")
    parser.add_argument("--prefix", type=Path, help="the installation they name `candidate` (default: the base)")
    parser.add_argument("--out", type=Path, required=True, help="a directory to create")
    parser.add_argument("--variant", type=parse_variant, action="append", required=True,
                        help="name=base|candidate[:jobs][,NAME=value...], given once for each variant")
    parser.add_argument("--rounds", type=int, default=5)
    parser.add_argument("--steps", default="cold", type=lambda text: text.split(","), help=f"of {', '.join(STEPS)}, in order")
    parser.add_argument("--trace", action="store_true", help="first one traced cold build of each variant")
    parser.add_argument("--hold", type=float, default=20, help="seconds without the owner's builds before a row")
    parser.add_argument("--owner", type=re.compile, default=re.compile("codex"),
                        help="a pattern of the commands whose builds no row may share (default: codex)")
    parser.add_argument("--min-idle", type=float, default=70, help="percent of the processors idle before a row")
    parser.add_argument("--wait", type=float, default=7200, help="the longest wait for that, in seconds")
    args = parser.parse_args()
    if len({v["name"] for v in args.variant}) != len(args.variant) or not set(args.steps) <= set(STEPS) or args.steps[0] != "cold":
        parser.error("variant names must differ, and the steps start with cold")
    out = args.out.resolve()
    out.mkdir()
    bench_lsp.prepare(out, args.checkout, args.prefix or args.base, args.base)
    configs = {v["name"]: variant_config(out, v) for v in args.variant}
    meta = dict(base=str(args.base.resolve()), candidate=str((args.prefix or args.base).resolve()), rounds=args.rounds,
                steps=args.steps, variants=args.variant, processors=os.cpu_count())
    (out / "meta.json").write_text(json.dumps(meta, indent=2) + "\n")
    if args.trace:
        traced = []
        for variant in args.variant:
            waited = wait_quiet(args.hold, args.wait, args.owner, args.min_idle)
            for found in trace(out, variant, configs[variant["name"]]):
                traced.append(dict(variant=variant["name"], waited=waited, **found))
            write(out / "trace.csv", traced)
    rows = []
    gate = lambda: wait_quiet(args.hold, args.wait, args.owner, args.min_idle)
    for index in range(1, args.rounds + 1):
        for variant in bench_cold.order(args.variant, index - 1):
            for found in variant_rows(out, variant, index, args.steps, configs[variant["name"]], args.owner, gate):
                rows.append(found)
                write(out / "rows.csv", rows)
                print(variant["name"], found["step"], index, round(found["build"], 3), round(found["total"], 3),
                      found["blocked"] and "SHARED", found["foreign"], flush=True)
    (out / "summary.json").write_text(json.dumps(summarize(rows), indent=2) + "\n")
    print((out / "summary.json").read_text())


if __name__ == "__main__":
    main()
