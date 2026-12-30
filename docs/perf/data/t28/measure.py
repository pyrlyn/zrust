"""Builds a program (cgu_bench.rs, or the one named second) in each configuration (interleaved compiles, then interleaved runs): wall, CPU, peak RSS, size."""
import json, os, statistics, subprocess, sys, tempfile, time
# Everything is found from where this file is: the zrust checkout it belongs to (built with `mise run build`) and
# the program beside it. The builds go to a new temporary directory, so nothing given on the command line names a path.
S = os.path.dirname(os.path.abspath(__file__))
W = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(S))))
if not os.path.isfile(os.path.join(W, "zig-out", "bin", "zrust")):
    sys.exit(f"measure: no zig-out/bin/zrust in {W}; run `mise run build` there")
runs = int(sys.argv[1]) if len(sys.argv) > 1 else 7
wanted = sys.argv[2] if len(sys.argv) > 2 else "cgu_bench"
# The name comes from the directory, not from the command line, so it cannot lead to another place.
programs = sorted(f.removesuffix(".rs") for f in os.listdir(S) if f.endswith(".rs"))
program = next((p for p in programs if p == wanted), None) or sys.exit(f"measure: no program {wanted}; there are {', '.join(programs)}")
OUT = tempfile.mkdtemp(prefix="t28-cgu-bench-")
print(f"measure: building in {OUT}")
ZR = [f"{W}/zig-out/bin/zrust", "rustc"]; ST = ["rustc", "+nightly-2026-11-24"]
configs = {"stock -O": ST + ["-O"], "stock -O cgu=1": ST + ["-O", "-Ccodegen-units=1"],
           "zrust -O": ZR + ["-O"], "zrust -O cgu=1": ZR + ["-O", "-Ccodegen-units=1"],
           "stock -O cgu=16": ST + ["-O", "-Ccodegen-units=16"],
           "stock -O cgu=16 lto=off": ST + ["-O", "-Ccodegen-units=16", "-Clto=off"],
           "zrust -O cgu=16": ZR + ["-O", "-Ccodegen-units=16"],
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
        _, wall, cpu, rss = timed(argv + [f"{S}/{program}.rs", "--edition", "2024", "-o", exe])
        rows.append({"config": name, "run": i, "phase": "compile", "wall_s": round(wall, 4), "cpu_s": round(cpu, 4), "max_rss_bytes": rss, "size_bytes": os.path.getsize(exe), "load1": round(os.getloadavg()[0], 2)})
for i in range(runs):
    for name in configs:
        out, wall, cpu, rss = timed([f"{OUT}/{name.replace(' ', '_')}"])
        rows.append({"config": name, "run": i, "phase": "run", "wall_s": round(wall, 4), "cpu_s": round(cpu, 4), "max_rss_bytes": rss, "output": out.decode().strip(), "load1": round(os.getloadavg()[0], 2)})
json.dump(rows, open(f"{OUT}/{program}.json", "w"), indent=1)
for name in configs:
    c = [r for r in rows if r["config"] == name and r["phase"] == "compile"]; r_ = [r for r in rows if r["config"] == name and r["phase"] == "run"]
    m = lambda rs, k: statistics.median(x[k] for x in rs)
    print(f"{name:24} compile {m(c,'wall_s'):.3f}s cpu {m(c,'cpu_s'):.3f}s rss {m(c,'max_rss_bytes')/2**20:.1f}MiB size {int(m(c,'size_bytes'))} | run {m(r_,'wall_s'):.3f}s | {sorted(set(x['output'] for x in r_))}")
