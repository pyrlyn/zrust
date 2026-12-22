"""Compare every valid char on the pinned rust-analyzer parser. Zero rounds runs the cold differential only."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import time

import backend_audit
from bench_cargo import create_output
import cargo_external
from bench_cold import breakdown, order, units
from bench_mir import MIN_IDLE, THRESHOLD, cpu_ticks, idle, summarize, write_csv
from mir_common import BIN, FIXTURES, PROFILE, ROOT, RUNNER, RUSTC, TARGET, environment, events

CARGO = Path(RUSTC).with_name("cargo")
ORACLE = FIXTURES / "whitespace.rs"
FLAGS = [arg for arg in PROFILE if arg.startswith("-C")] + ["-Zinline-mir=no"]
MODES = ["stock", "interp", "tiered"]
TRANSITIVE_MODES = ("transitive", "shared")
DEP_MODES = ("deps", *TRANSITIVE_MODES)
RECHECK_MODES = ("recheck", *DEP_MODES)
WARM_MODES = ("warm", *RECHECK_MODES)
MIR_MODES = ("mir", *WARM_MODES)
NBSP = 0x00A0
INPUTS = 0x110000 - 0x800  # Unicode scalar values exclude UTF-16 surrogates.


def trace_metrics(mode, log):
    trace = events(log)
    e = dict(trace)
    names = [name for name, _ in trace]
    stamps = [data["ns"] for _, data in trace]
    native = INPUTS - THRESHOLD if mode == "tiered" else 0
    if (len(e) != len(trace) or sorted(stamps) != stamps or backend_audit.read(log.splitlines()) or
            names[:4] != ["frontend_done", "prepared", "first_step", "first_result"] or names[-1] != "result" or
            e["prepared"]["functions"] != 2 or e["first_result"]["arg"] or e["first_result"]["value"] or
            e["result"]["status"] or e["result"]["inputs"] != INPUTS or e["result"]["native_calls"] != native):
        raise RuntimeError(f"unexpected parser execution\n{log}")
    done = e["frontend_done"]
    row = dict(frontend_done_ns=done["ns"], export_ns=done["export_ns"],
               decode_ns=e["prepared"]["ns"] - done["ns"], first_step_ns=e["first_step"]["ns"],
               vm_first_result_ns=e["first_result"]["ns"], native_calls=native,
               runner_rss=e["result"]["runner_rss"], children_rss=e["result"]["children_rss"],
               execution_ns=e["result"]["ns"] - e["first_step"]["ns"])
    if native:
        if (names[4:-1] != ["jit_attempt", "jit_done", "steady", "native_return"] or
                e["jit_attempt"]["id"] == e["prepared"]["root"] or
                e["jit_attempt"]["entries"] != THRESHOLD or e["jit_done"]["ready"] != 1 or
                e["native_return"]["entry"] != THRESHOLD + 1 or e["native_return"]["arg"] != THRESHOLD or
                e["native_return"]["value"] != 1):
            raise RuntimeError(f"missing native return for U+0020 on entry 33\n{log}")
        row.update(jit_ns=e["jit_done"]["ns"] - e["jit_attempt"]["ns"],
                   pause_ns=e["steady"]["ns"] - e["jit_attempt"]["ns"],
                   native_entry=e["native_return"]["entry"])
    elif names[4:-1] != ["steady"]:
        raise RuntimeError(f"unexpected promotion\n{log}")
    row["steady_ns"] = e["result"]["ns"] - e["steady"]["ns"]
    return row


def stock_link(root, env, target, package):
    # Cargo may use separate output directories for every dependency.
    build = [CARGO, "rustc", "--lib", "--offline", "--locked", "--timings", "--profile=dev",
             "--message-format=json-render-diagnostics", "--target=" + TARGET, "-p", package, "--", *FLAGS]
    result = subprocess.run(build, cwd=root, env=env, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(result.stderr)
    artifacts = [json.loads(line) for line in result.stdout.splitlines()]
    libraries = [a for a in artifacts if a["reason"] == "compiler-artifact"]
    crate = package.replace("-", "_")
    library, = [a for a in libraries if a["target"]["name"] == crate and not a["fresh"]]
    # This nightly puts full metadata in a separate file even for linked libraries.
    externs = [f"--extern={crate}={p}" for p in library["filenames"] if p.endswith((".rmeta", ".rlib"))]
    dirs = {Path(p).parent for a in libraries for p in a["filenames"] if p.endswith(".rlib")}
    return [RUSTC, *PROFILE, ORACLE, "--cfg", crate, *externs, *(f"-Ldependency={d}" for d in sorted(dirs)),
            "-o", target / "oracle"]


def cargo_env():
    env = dict(environment(), RUSTC=RUSTC, CARGO_INCREMENTAL="0")
    # Apply the same job budget to stock Rust and both runner modes.
    for name in ("CARGO_HOME", "CARGO_BUILD_JOBS"):
        if name in os.environ:
            env[name] = os.environ[name]
    env.pop("RUSTFLAGS", None)
    return env


def measure(root, target, mode, scenario, index, package, flags, *, transitive=None):
    env = dict(cargo_env(), CARGO_TARGET_DIR=str(target))
    row = dict(case=package, mode=mode, scenario=scenario, round=index)
    stock = mode == "stock"
    if stock:
        env["CARGO_BUILD_BUILD_DIR"] = str(target)
        cmd = [target / "oracle"]
    else:
        target /= "zrust-mir"
        cmd = [RUNNER, "--trace", f"--manifest-path={root}/Cargo.toml", f"--package={package}", *flags]
    timing = target / "cargo-timings/cargo-timing.html"
    # Every Cargo launch must replace the report. A direct rustc run or hit must leave it absent.
    timing.unlink(missing_ok=True)

    # A common parent observes the first result before either mode writes its large answer buffer.
    # Redirect stdout to a file so the child cannot block waiting for a simultaneous pipe drain.
    with tempfile.TemporaryFile() as output:
        launch = start = time.perf_counter_ns()
        if stock:
            link = stock_link(root, env, target, package)
            built = time.perf_counter_ns()
            subprocess.run(link, cwd=root, env=env, check=True)
            launch = time.perf_counter_ns()
            row.update(build_ns=built - start, oracle_build_ns=launch - built)
        with subprocess.Popen(cmd, cwd=root, env=env, stderr=subprocess.PIPE, stdout=output) as proc:
            lines = []
            for line in proc.stderr:
                if line.startswith((b"mir first_result ", b"stock first_result ")):
                    row["first_result_ns"] = time.perf_counter_ns() - start
                lines.append(line)
            code = proc.wait()
        end = time.perf_counter_ns()
        output.seek(0)
        answers = output.read()
    log = b"".join(lines).decode()
    if (code or "first_result_ns" not in row or len(answers) != INPUTS or
            answers.count(0) + answers.count(1) != INPUTS):
        raise RuntimeError(f"invalid {mode} sweep ({len(answers)} bytes, status {code})\n{log}")
    if stock:
        if log != f"stock first_result value={answers[0]}\n":
            raise RuntimeError(log)
        row.update(launch_ns=end - launch)
    elif any(target.rglob(f"lib{package.replace('-', '_')}*.rlib")):
        raise RuntimeError(f"MIR mode produced an archive for {package}")
    row.update(total_ns=end - start, positives=answers.count(1), inputs=len(answers),
               sha256=hashlib.sha256(answers).hexdigest())
    if mode in MIR_MODES:
        trace = dict(events(log))
        done = trace["frontend_done"]
        row.update({k: done[k] for k in ("mir_hit", "mir_stored", "mir_lookup_ns", "mir_store_ns", "root_analyses")})
        if mode in WARM_MODES:
            row.update({k: done[k] for k in
                        ("warm_hit", "warm_stored", "warm_lookup_ns", "warm_store_ns", "cargo_runs", "rustc_rss")})
            if not row["warm_hit"] and not row["warm_stored"]:
                raise RuntimeError(f"warm entry was not published for {package}: {log}")
            if mode in RECHECK_MODES:
                row.update(rechecked=done["rechecked"], recheck_ns=done["recheck_ns"])
            if mode in DEP_MODES:
                row.update(dep_analyses=done["dep_analyses"], dep_recheck_ns=done["dep_recheck_ns"])
            if mode in TRANSITIVE_MODES:
                row["transitive_recheck_ns"] = done["transitive_recheck_ns"]
            if transitive and transitive.shared:
                row["consumer_recheck_ns"] = done["consumer_recheck_ns"]
            if not row["cargo_runs"]:
                if timing.exists():
                    raise RuntimeError(f"unexpected Cargo timing report for {package}: {log}")
                # Direct checks must execute rustc. A warm hit must spawn no children.
                compiler = bool(row.get("rechecked"))
                if bool(row["rustc_rss"]) != compiler or bool(trace["result"]["children_rss"]) != compiler:
                    raise RuntimeError(f"unexpected child activity for {package}: {log}")
                row["cargo_units"] = 0
                return row, answers, log
    # Cargo can start the root as soon as its dependencies' metadata is available.
    data = units(timing.read_text())
    row["cargo_units"] = len(data)
    unit, = [u for u in data if u["name"] == package]
    dependencies = [u for u in data if u is not unit]
    if scenario == "edit" and package not in ("stdx", "parser"):
        expected = transitive.dependencies if transitive else ["parser"]
        if sorted(u["name"] for u in dependencies) != expected:
            raise RuntimeError(f"expected {expected} to rebuild before {package}: {data}")
        if transitive:
            for dep in dependencies:
                if dep["duration"] <= 0:
                    raise RuntimeError(f"invalid Cargo unit timing for {dep}")
                row[dep["name"] + "_unit_ns"] = round(dep["duration"] * 1e9)
    elif (scenario == "cold") != bool(dependencies):
        raise RuntimeError(f"unexpected Cargo units for {scenario}: {data}")
    # Bracket dependency work independently of Cargo's setup and any overlap
    # with the root unit. Parallel units share the same wall clock.
    if dependencies:
        first = min(unit["start"] for unit in dependencies)
        last = max(unit["start"] + unit["duration"] for unit in dependencies)
        row["dependencies_ns"] = round((last - first) * 1e9)
    phases, = breakdown(mode, [unit])
    if mode in MIR_MODES:
        # Cargo times the wrapper on every run. A real rustc analysis also
        # reports a separate frontend section inside that interval.
        if (phases["frontend"] != "") != bool(row["root_analyses"]):
            raise RuntimeError(f"unexpected frontend timing for {package}: {unit}")
    prefix = "parser" if package == "parser" else "root"
    for phase in ("frontend", "codegen"):
        if phases[phase] != "":
            row[f"{prefix}_{phase}_ns"] = round(phases[phase] * 1e9)
    row[f"cargo_to_{prefix}_ns"] = round(unit["start"] * 1e9)
    row[f"{prefix}_ns"] = round(unit["duration"] * 1e9)
    return row, answers, log


def sample(root, target, mode, scenario, index, package, *, extra=()):
    flags = [f"--threshold={THRESHOLD}", "--root=parser::is_rust_whitespace", *extra]
    if mode == "interp":
        flags.append("--no-jit")
    row, answers, log = measure(root, target, mode, scenario, index, package, flags)
    edited = scenario in ("edit", "edit_hit")
    if row["positives"] != 11 + int(edited) or not answers[0x200e] or answers[NBSP] != edited:
        raise RuntimeError(f"invalid {mode} whitespace table")
    if mode != "stock":
        row.update(trace_metrics("tiered" if mode in MIR_MODES else mode, log))
    return row, answers


def group(root, scratch, scenario, index, idle_wait, package, modes=MODES, run=sample):
    # Force another frontend run in the private git archive without changing any source bytes.
    if scenario != "cold":
        (root / f"crates/{package}/src/lib.rs").touch()
    # Wait only before a complete group. Keep every measured group, including busy ones.
    pre = None
    for _ in range(idle_wait):
        before = cpu_ticks()
        time.sleep(1)
        pre = idle(before)
        if pre >= MIN_IDLE:
            break
    batch, answers = [], {}
    before = cpu_ticks()
    for mode in order(modes, index):
        row, answers[mode] = run(root, scratch / mode, mode, scenario, index, package)
        batch.append(row)
    during = idle(before)
    if any(data != answers["stock"] for data in answers.values()):
        raise RuntimeError("Unicode sweep differs from the stock oracle")
    print(f"{package} {scenario} {index} matched {INPUTS} inputs, {batch[0]['positives']} true, idle {during}%",
          flush=True)
    return [dict(row, pre_idle=pre, idle=during, accepted=1) for row in batch]


def benchmark(description, rounds, packages, run, *, argv=None, prepare=None, fixtures=(), scenarios=None, **settings):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument("--source", required=True, type=Path, help="clean pinned rust-analyzer checkout")
    parser.add_argument("--rounds", type=int, default=rounds,
                        help=f"measurement rounds (default {rounds}, 0 for a correctness pass)")
    parser.add_argument("--idle-wait", type=int, default=0, help=f"seconds to wait for {MIN_IDLE}%% CPU idle per group")
    parser.add_argument("--out", help="new directory for raw data, summary and host details, under an existing parent only you can write to")
    args = parser.parse_args(argv)
    if platform.system() != "Darwin" or platform.machine() != "arm64" or min(args.rounds, args.idle_wait) < 0:
        parser.error("requires Apple Silicon and nonnegative rounds and wait")
    try:
        out = create_output(args.out) if args.out is not None else None
    except (OSError, argparse.ArgumentTypeError) as error:
        parser.error(str(error))
    if out is not None:
        def read(*cmd):
            return subprocess.check_output(cmd, text=True, cwd=ROOT).strip()

        info = dict(commit=read("git", "rev-parse", "HEAD"), source=cargo_external.RUST_ANALYZER["commit"],
                    rustc=read(RUSTC, "-vV"), cargo=read(CARGO, "-V"), zig=read("zig", "version"),
                    host=read("sw_vers"), cpu=read("sysctl", "-n", "machdep.cpu.brand_string"),
                    cpus=os.cpu_count(), target=TARGET, flags=FLAGS, rounds=args.rounds, **settings,
                    idle_wait=args.idle_wait, min_idle=MIN_IDLE, cargo_build_jobs=os.environ.get("CARGO_BUILD_JOBS"),
                    sha256={str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in
                            (RUNNER, BIN.parent / "lib/libzrust_shim.dylib", ROOT / "build.zig.zon", ORACLE, *fixtures)})
        (out / "host.json").write_text(json.dumps(info, indent=2) + "\n")
    rows = []
    default_cases = ("cold", "prepared") if args.rounds else ("cold",)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "rust-analyzer"
        cargo_external.create(root, args.source)
        if prepare:
            prepare(root)
        for index in range(max(1, args.rounds)):
            with tempfile.TemporaryDirectory(dir=tmp) as scratch:
                for package in order(packages, index):
                    cases = scenarios(root, package) if scenarios else default_cases
                    for case in cases:
                        rows.extend(run(root, Path(scratch) / package, case, index, args.idle_wait, package))
                if out is not None:
                    write_csv(out / "raw.csv", rows)
                    write_csv(out / "summary.csv", list(summarize(rows)))


def main():
    benchmark(__doc__, 9, ["parser"], group, threshold=THRESHOLD)


if __name__ == "__main__":
    main()
