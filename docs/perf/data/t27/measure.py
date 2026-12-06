"""Interleaved compiles of one file by two zrust builds: wall, CPU, peak RSS (wait4), output size."""
import os, subprocess, sys, time, json, statistics
src, runs, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
builds = dict(arg.split("=", 1) for arg in sys.argv[4:])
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
