#!/usr/bin/env python3
"""Tokio's library and its unit tests, optimized, with sixteen codegen units and with one: clean builds, a build with
nothing changed, and builds after an edit of one function body under `-C incremental`. Prints a CSV row per build.

The compilers take turns at every edit. CPU time is the build's own, so it says more than the wall clock on a busy machine.

Usage: tokio_units.py <tokio checkout> <work directory> <edits> <name>=<rustc>...
The checkout is edited while this runs and put back at the end. `<name>`s that start with `stock` get no ZRUST variable.
"""
import os, re, resource, shutil, subprocess, sys, time
from pathlib import Path

tokio, work, edits = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve(), int(sys.argv[3])
compilers = [argument.split("=", 1) for argument in sys.argv[4:]]
source = tokio / "tokio/src/util/rand.rs"
original = source.read_text()
place = "pub(crate) fn fastrand_n(&mut self, n: u32) -> u32 {"
assert original.count(place) == 1, "the function to edit is not where it was"
work.mkdir(parents=True, exist_ok=True)


def build(name, compiler, units, incremental, step, number):
    target = work / f"{name}-{units}"
    env = {k: v for k, v in os.environ.items() if not k.startswith("ZRUST_") and k not in ("RUSTFLAGS", "RUSTC_WRAPPER")}
    env |= {"RUSTC": compiler, "RUSTUP_TOOLCHAIN": "nightly-2026-11-24", "CARGO_TARGET_DIR": str(target), "CARGO_NET_OFFLINE": "true",
            "CARGO_PROFILE_RELEASE_CODEGEN_UNITS": str(units), "CARGO_INCREMENTAL": str(int(incremental))}
    live = work / "live"
    live.write_text("")
    if not name.startswith("stock"):
        env |= {"ZRUST_INCREMENTAL": "always", "ZRUST_CACHE_VERBOSE": str(live)}
    used = resource.getrusage(resource.RUSAGE_CHILDREN)
    load, start = os.getloadavg()[0], time.perf_counter()
    done = subprocess.run(["cargo", "test", "-p", "tokio", "--features", "full", "--lib", "--release", "--no-run"],
                          cwd=tokio, env=env, text=True, capture_output=True)
    wall = time.perf_counter() - start
    now = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = now.ru_utime + now.ru_stime - used.ru_utime - used.ru_stime
    if done.returncode:
        raise SystemExit(done.stderr)
    test = Path(re.search(r"Executable .*\((.*)\)", done.stderr)[1])
    reused = re.findall(r"zrust: tokio: (reused .*) codegen", live.read_text())
    print(f"{number},{name},{units},{step},{wall:.2f},{cpu:.2f},{load:.0f},{(tokio / test).stat().st_size},{reused[-1] if reused else ''}", flush=True)
    return target, tokio / test


print("edit,compiler,units,step,wall_s,cpu_s,load,test_bytes,reuse")
try:
    for units in (16, 1):
        for name, compiler in compilers:
            target, _ = build(name, compiler, units, False, "clean", "")
            shutil.rmtree(target)
            _, test = build(name, compiler, units, True, "clean incremental", "")
            build(name, compiler, units, True, "nothing changed", "")
            ran = subprocess.run([test, "-q"], cwd=tokio / "tokio", text=True, capture_output=True)
            print("#", name, units, "tests:", re.search(r"test result: .*", ran.stdout)[0], flush=True)
        for number in range(edits):
            source.write_text(original.replace(place, f"{place}\n        std::hint::black_box({number}u8);"))
            for name, compiler in compilers[:: 1 if number % 2 == 0 else -1]:
                build(name, compiler, units, True, "body edit", number)
        source.write_text(original)
        for name, _ in compilers:
            shutil.rmtree(work / f"{name}-{units}")
finally:
    source.write_text(original)
