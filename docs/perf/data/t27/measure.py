"""Interleaved compiles of one file by two zrust builds: wall, CPU, peak RSS (wait4), output size."""
import os, subprocess, sys, time, json, statistics


def zig_out(name):
    """A zrust build: the zig-out directory holding bin/zrust."""
    path = os.path.realpath(os.path.expanduser(name))
    if not os.path.isfile(os.path.join(path, "bin", "zrust")):
        sys.exit(f"measure: no bin/zrust in {path}")
    return path


def output_dir(name):
    """A directory to write into, made if missing; never an existing file or symlink."""
    path = os.path.abspath(os.path.expanduser(name))
    if os.path.islink(path) or (os.path.exists(path) and not os.path.isdir(path)):
        sys.exit(f"measure: {path} is not a directory")
    os.makedirs(path, exist_ok=True)
    return os.path.realpath(path)


src, runs, out = os.path.realpath(sys.argv[1]), int(sys.argv[2]), output_dir(sys.argv[3])
if not os.path.isfile(src) or not src.endswith(".rs"):
    sys.exit(f"measure: {src} is not a Rust source file")
builds = {name: zig_out(path) for name, path in (arg.split("=", 1) for arg in sys.argv[4:])}
rows = []
for i in range(runs):
    for name, zig_out in builds.items():
        exe = f"{out}/{name}-{i}"
        t = time.perf_counter()
        p = subprocess.Popen([f"{zig_out}/bin/zrust", "rustc", src, "-o", exe], env={k: v for k, v in os.environ.items() if not k.startswith("ZRUST_")})
        _, st, ru = os.wait4(p.pid, 0)
        wall = time.perf_counter() - t
        assert os.waitstatus_to_exitcode(st) == 0
        rows.append({"build": name, "run": i, "wall_s": round(wall, 4), "cpu_s": round(ru.ru_utime + ru.ru_stime, 4),
                     "max_rss_bytes": ru.ru_maxrss, "size_bytes": os.path.getsize(exe), "load1": os.getloadavg()[0]})
json.dump(rows, open(f"{out}/measure.json", "w"), indent=1)
for name in builds:
    r = [x for x in rows if x["build"] == name]
    med = lambda k: statistics.median(x[k] for x in r)
    print(name, "wall", med("wall_s"), "cpu", med("cpu_s"), "rss MiB", round(med("max_rss_bytes") / 2**20, 1), "size", med("size_bytes"))
