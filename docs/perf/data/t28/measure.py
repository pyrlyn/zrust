"""Builds cgu_bench.rs in each configuration (interleaved compiles, then interleaved runs): wall, CPU, peak RSS, size."""
import json, os, statistics, subprocess, sys, time
S = os.path.dirname(os.path.abspath(__file__))


def checkout(name):
    """A zrust checkout with a build in it: the directory holding zig-out/bin/zrust."""
    path = os.path.realpath(os.path.expanduser(name))
    if not os.path.isfile(os.path.join(path, "zig-out", "bin", "zrust")):
        sys.exit(f"measure: no zig-out/bin/zrust in {path}; run `mise run build` there")
    return path


def output_dir(name):
    """A directory to write into, made if missing; never an existing file or symlink."""
    path = os.path.abspath(os.path.expanduser(name))
    if os.path.islink(path) or (os.path.exists(path) and not os.path.isdir(path)):
        sys.exit(f"measure: {path} is not a directory")
    os.makedirs(path, exist_ok=True)
    return os.path.realpath(path)


W, runs, OUT = checkout(sys.argv[1]), int(sys.argv[2]), output_dir(sys.argv[3])
ZR = [f"{W}/zig-out/bin/zrust", "rustc"]; ST = ["rustc", "+nightly-2026-11-24"]
configs = {"stock -O": ST + ["-O"], "stock -O cgu=1": ST + ["-O", "-Ccodegen-units=1"],
           "zrust -O": ZR + ["-O"], "zrust -O cgu=1": ZR + ["-O", "-Ccodegen-units=1"],
           "stock -O0": ST, "zrust -O0": ZR}
env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_")}
def timed(argv):
    t = time.perf_counter(); p = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE); out = p.stdout.read()
    _, st, ru = os.wait4(p.pid, 0); assert os.waitstatus_to_exitcode(st) == 0, argv
    return out, time.perf_counter() - t, ru.ru_utime + ru.ru_stime, ru.ru_maxrss
rows = []
for i in range(runs):
    for name, argv in configs.items():
        exe = f"{OUT}/{name.replace(' ', '_')}"
        _, wall, cpu, rss = timed(argv + [f"{S}/cgu_bench.rs", "--edition", "2024", "-o", exe])
        rows.append({"config": name, "run": i, "phase": "compile", "wall_s": round(wall, 4), "cpu_s": round(cpu, 4), "max_rss_bytes": rss, "size_bytes": os.path.getsize(exe), "load1": round(os.getloadavg()[0], 2)})
for i in range(runs):
    for name in configs:
        out, wall, cpu, rss = timed([f"{OUT}/{name.replace(' ', '_')}"])
        rows.append({"config": name, "run": i, "phase": "run", "wall_s": round(wall, 4), "cpu_s": round(cpu, 4), "max_rss_bytes": rss, "output": out.decode().strip(), "load1": round(os.getloadavg()[0], 2)})
json.dump(rows, open(f"{OUT}/cgu_bench.json", "w"), indent=1)
for name in configs:
    c = [r for r in rows if r["config"] == name and r["phase"] == "compile"]; r_ = [r for r in rows if r["config"] == name and r["phase"] == "run"]
    m = lambda rs, k: statistics.median(x[k] for x in rs)
    print(f"{name:16} compile {m(c,'wall_s'):.3f}s cpu {m(c,'cpu_s'):.3f}s rss {m(c,'max_rss_bytes')/2**20:.1f}MiB size {int(m(c,'size_bytes'))} | run {m(r_,'wall_s'):.3f}s | {sorted(set(x['output'] for x in r_))}")
