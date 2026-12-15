"""Interleaved compiles of tests/run-pass/bit_reverse.rs by two zrust builds: wall, CPU, peak RSS (wait4), size.

`after` is the zrust checkout this file is in (built with `mise run build`); `before` is `main` at BEFORE, which
this script extracts with `git archive` into a new temporary directory and builds there. Nothing given on the
command line names a path: the one argument is the number of runs (15 by default).
"""
import json, os, statistics, subprocess, sys, tempfile, time

BEFORE = "688bacca2d4666fd0ed7ca20bf619b5194988581"
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(HERE))))
SOURCE = os.path.join(ROOT, "tests", "run-pass", "bit_reverse.rs")
if not os.path.isfile(os.path.join(ROOT, "zig-out", "bin", "zrust")):
    sys.exit(f"measure: no zig-out/bin/zrust in {ROOT}; run `mise run build` there")
runs = int(sys.argv[1]) if len(sys.argv) > 1 else 15
out = tempfile.mkdtemp(prefix="t27-measure-")
before = os.path.join(out, "before")
os.mkdir(before)
archive = subprocess.run(["git", "-C", ROOT, "archive", BEFORE], capture_output=True, check=True).stdout
# Without its mise.toml, which mise would refuse as untrusted: the tools are this checkout's (same pins at BEFORE).
subprocess.run(["tar", "-x", "--exclude", "mise.toml", "-C", before], input=archive, check=True)
subprocess.run(["mise", "exec", "--", "zig", "build", "--build-file", os.path.join(before, "build.zig"),
                "--prefix", os.path.join(before, "zig-out")], cwd=ROOT, check=True)
builds = {"before": os.path.join(before, "zig-out"), "after": os.path.join(ROOT, "zig-out")}
env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_")}
rows = []
for i in range(runs):
    for name, zig_out in builds.items():
        exe = os.path.join(out, f"{name}-{i}")
        t = time.perf_counter()
        p = subprocess.Popen([os.path.join(zig_out, "bin", "zrust"), "rustc", SOURCE, "-o", exe], env=env)
        _, st, ru = os.wait4(p.pid, 0)
        wall = time.perf_counter() - t
        assert os.waitstatus_to_exitcode(st) == 0
        rows.append({"build": name, "run": i, "wall_s": round(wall, 4), "cpu_s": round(ru.ru_utime + ru.ru_stime, 4),
                     "max_rss_bytes": ru.ru_maxrss, "size_bytes": os.path.getsize(exe), "load1": os.getloadavg()[0]})
with open(os.path.join(out, "measure.json"), "w") as f:
    json.dump(rows, f, indent=1)
print(f"measure: raw data in {out}/measure.json")
for name in builds:
    r = [x for x in rows if x["build"] == name]
    med = lambda k: statistics.median(x[k] for x in r)
    print(name, "wall", med("wall_s"), "cpu", med("cpu_s"), "rss MiB", round(med("max_rss_bytes") / 2**20, 1), "size", med("size_bytes"))
