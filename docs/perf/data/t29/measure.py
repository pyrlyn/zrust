"""Unoptimized builds of Forge's single-file benchmark programs, head to head on one host: zrust before and after a
change (T29 to T32), stock rustc, and Forge's code generator. Per program and build: compile wall, CPU and peak RSS
(wait4), executable size; then interleaved runs of every executable, whose output must be stock rustc's.

`after` is the zrust checkout this file is in (built with `mise run build`); `before` is a commit from BEFORES, which
this script extracts with `git archive` into a new temporary directory and builds there. Forge is a checkout of
FORGE_COMMIT at FORGE with its code generator built (`cargo build --release`) at FORGE_DYLIB; its programs are
FORGE/bench/programs, and it runs on the nightly it pins. Nothing given on the command line names a path: the first
argument is the number of runs (3 by default), the second the name of the `before` build in BEFORES (`main` by
default). FORGE is a checkout next to this one; edit it and FORGE_DYLIB for another place.
"""
import hashlib, json, os, statistics, subprocess, sys, tempfile, time

# The commits a change is measured against, by name: the command line picks one and never gives git a value of its own.
BEFORES = {
    "main": "688bacca2d4666fd0ed7ca20bf619b5194988581",  # T29 against main
    "t29": "602184385ed13aee146ce88d7e8bfdd13f184e9d",  # T30 against T29
    "t30": "053d9e1713ba9538dcf0c28951e881033d9f6ab6",  # T31 against T30
    "t31": "10e49965640e0a85c833d017b3653fadd6070dff",  # T32 against T31
}
FORGE_COMMIT = "7c42b09e87f35f09ba536f9d76fa8e2b1b920615"
STOCK = "+nightly-2026-11-24"
FORGE_NIGHTLY = "+nightly-2026-11-13"
FLAGS = ["-Copt-level=0", "-Cpanic=abort", "-Cdebuginfo=0", "--edition", "2021"]

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(HERE))))
# A checkout of Forge next to this one, its code generator built where `cargo build --release` puts it.
FORGE = os.path.join(os.path.dirname(ROOT), "forge")
FORGE_DYLIB = os.path.join(FORGE, "target", "release", "librustc_codegen_forge.dylib")
PROGRAMS = os.path.join(FORGE, "bench", "programs")
runs = int(sys.argv[1]) if len(sys.argv) > 1 else 3
name = sys.argv[2] if len(sys.argv) > 2 else "main"
if name not in BEFORES:
    sys.exit(f"measure: no `before` build named `{name}`; one of {', '.join(BEFORES)}")
BEFORE = BEFORES[name]
if not os.path.isfile(os.path.join(ROOT, "zig-out", "bin", "zrust")):
    sys.exit(f"measure: no zig-out/bin/zrust in {ROOT}; run `mise run build` there")
head = subprocess.run(["git", "-C", FORGE, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout
if head.strip() != FORGE_COMMIT or not os.path.isfile(FORGE_DYLIB):
    sys.exit(f"measure: {FORGE} is not Forge at {FORGE_COMMIT} with its code generator built")
out = tempfile.mkdtemp(prefix="head-to-head-")
before = os.path.join(out, "before")
os.mkdir(before)
archive = subprocess.run(["git", "-C", ROOT, "archive", BEFORE], capture_output=True, check=True).stdout
# Without its mise.toml, which mise would refuse as untrusted: the tools are this checkout's (same pins at BEFORE).
subprocess.run(["tar", "-x", "--exclude", "mise.toml", "-C", before], input=archive, check=True)
subprocess.run(["mise", "exec", "--", "zig", "build", "--build-file", os.path.join(before, "build.zig"),
                "--prefix", os.path.join(before, "zig-out")], cwd=ROOT, check=True)
builds = {
    "stock": ["rustc", STOCK],
    "zrust-before": [os.path.join(before, "zig-out", "bin", "zrust"), "rustc"],
    "zrust-after": [os.path.join(ROOT, "zig-out", "bin", "zrust"), "rustc"],
    "forge": ["rustc", FORGE_NIGHTLY, f"-Zcodegen-backend={FORGE_DYLIB}"],
}
env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "RUSTUP_TOOLCHAIN"))}


def timed(argv):
    """Exit code, standard output, wall, CPU and peak RSS of a process and the children it waited for."""
    with tempfile.TemporaryFile() as stdout:
        t = time.perf_counter()
        p = subprocess.Popen(argv, env=env, stdout=stdout, stderr=subprocess.DEVNULL)
        _, status, usage = os.wait4(p.pid, 0)
        wall = time.perf_counter() - t
        stdout.seek(0)
        return os.waitstatus_to_exitcode(status), stdout.read(), wall, usage.ru_utime + usage.ru_stime, usage.ru_maxrss


programs = sorted(name[:-3] for name in os.listdir(PROGRAMS) if name.endswith(".rs"))
rows = []
for program in programs:
    for name, argv in builds.items():
        exe = os.path.join(out, f"{program}.{name}")
        code, _, wall, cpu, rss = timed(argv + FLAGS + [os.path.join(PROGRAMS, program + ".rs"), "-o", exe])
        assert code == 0, (program, name)
        rows.append({"program": program, "build": name, "phase": "compile", "wall_s": round(wall, 4),
                     "cpu_s": round(cpu, 4), "max_rss_bytes": rss, "size_bytes": os.path.getsize(exe)})
for i in range(runs):
    for program in programs:
        for name in builds:
            code, stdout, wall, cpu, rss = timed([os.path.join(out, f"{program}.{name}")])
            rows.append({"program": program, "build": name, "phase": "run", "run": i, "exit": code,
                         "wall_s": round(wall, 4), "cpu_s": round(cpu, 4), "max_rss_bytes": rss,
                         "output_sha256": hashlib.sha256(stdout).hexdigest()[:16], "load1": os.getloadavg()[0]})
with open(os.path.join(out, "measure.json"), "w") as f:
    json.dump({"flags": FLAGS, "before": BEFORE, "forge": FORGE_COMMIT, "rows": rows}, f, indent=1)
print(f"measure: raw data in {out}/measure.json")
print(f"{'program':14}" + "".join(f"{name:>16}" for name in builds) + "   (run CPU median, s)")
for program in programs:
    want = {r["output_sha256"] for r in rows if r["program"] == program and r["build"] == "stock" and r["phase"] == "run"}
    cells = []
    for name in builds:
        r = [x for x in rows if x["program"] == program and x["build"] == name and x["phase"] == "run"]
        same = {x["output_sha256"] for x in r} == want and all(x["exit"] == 0 for x in r)
        cells.append(f"{statistics.median(x['cpu_s'] for x in r):15.3f}{' ' if same else '!'}")
    print(f"{program:14}" + "".join(cells))
