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


def stock_link(root, env, target):
    # Cargo may use separate output directories for every dependency.
    build = [CARGO, "rustc", "--lib", "--offline", "--locked", "--timings", "--profile=dev",
             "--message-format=json-render-diagnostics", "--target=" + TARGET, "-p", "parser", "--", *FLAGS]
    result = subprocess.run(build, cwd=root, env=env, capture_output=True, text=True)
    if result.returncode:
        raise RuntimeError(result.stderr)
    artifacts = [json.loads(line) for line in result.stdout.splitlines()]
    libraries = [a for a in artifacts if a["reason"] == "compiler-artifact"]
    parser, = [a for a in libraries if a["target"]["name"] == "parser" and not a["fresh"]]
    # This nightly puts full metadata in a separate file even for linked libraries.
    externs = [f"--extern=parser={p}" for p in parser["filenames"] if p.endswith((".rmeta", ".rlib"))]
    dirs = {Path(p).parent for a in libraries for p in a["filenames"] if p.endswith(".rlib")}
    return [RUSTC, *PROFILE, ORACLE, *externs, *(f"-Ldependency={d}" for d in sorted(dirs)), "-o", target / "oracle"]


def sample(root, target, mode, scenario, index):
    env = dict(environment(), RUSTC=RUSTC, CARGO_TARGET_DIR=str(target), CARGO_INCREMENTAL="0")
    if "CARGO_HOME" in os.environ:
        env["CARGO_HOME"] = os.environ["CARGO_HOME"]
    env.pop("RUSTFLAGS", None)
    row = dict(case="parser", mode=mode, scenario=scenario, round=index)
    stock = mode == "stock"
    if stock:
        env["CARGO_BUILD_BUILD_DIR"] = str(target)
        cmd = [target / "oracle"]
    else:
        target /= "zrust-mir"
        cmd = [RUNNER, "--trace", f"--threshold={THRESHOLD}", f"--manifest-path={root}/Cargo.toml",
               "--package=parser", "--root=parser::is_rust_whitespace"]
        if mode == "interp":
            cmd.append("--no-jit")

    # A common parent observes the first result before either mode writes its large answer buffer.
    # Redirect stdout to a file so the child cannot block waiting for a simultaneous pipe drain.
    with tempfile.TemporaryFile() as output:
        launch = start = time.perf_counter_ns()
        if stock:
            link = stock_link(root, env, target)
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
    if (code or "first_result_ns" not in row or len(answers) != INPUTS or answers.count(1) != 11 or
            answers.count(0) != INPUTS - 11 or not answers[0x200e] or answers[0xa0]):
        raise RuntimeError(f"invalid {mode} sweep ({len(answers)} bytes, status {code})\n{log}")
    if stock:
        if log != "stock first_result value=0\n":
            raise RuntimeError(log)
        row.update(launch_ns=end - launch)
    else:
        row.update(trace_metrics(mode, log))
        if any(target.rglob("libparser*.rlib")):
            raise RuntimeError("MIR mode produced a parser archive")
    # Cargo can start parser as soon as its dependencies' metadata is available.
    # Its start offset is a wall-clock dependency estimate, not summed compiler CPU time.
    data = units((target / "cargo-timings/cargo-timing.html").read_text())
    parser, = [unit for unit in data if unit["name"] == "parser"]
    if (scenario == "cold") != (len(data) > 1):
        raise RuntimeError(f"unexpected Cargo units for {scenario}: {data}")
    # Bracket dependency work independently of Cargo's setup and any overlap
    # with the final parser unit. Parallel units share the same wall clock.
    dependencies = [unit for unit in data if unit is not parser]
    if dependencies:
        first = min(unit["start"] for unit in dependencies)
        last = max(unit["start"] + unit["duration"] for unit in dependencies)
        row["dependencies_ns"] = round((last - first) * 1e9)
    phases, = breakdown(mode, [parser])
    for phase in ("frontend", "codegen"):
        if phases[phase] != "":
            row[f"parser_{phase}_ns"] = round(phases[phase] * 1e9)
    row.update(total_ns=end - start, cargo_units=len(data), cargo_to_parser_ns=round(parser["start"] * 1e9),
               parser_ns=round(parser["duration"] * 1e9), positives=answers.count(1), inputs=len(answers),
               sha256=hashlib.sha256(answers).hexdigest())
    return row, answers


def group(root, scratch, scenario, index, idle_wait):
    # Force another frontend run in the private git archive without changing any source bytes.
    if scenario == "prepared":
        (root / "crates/parser/src/lib.rs").touch()
    # Wait only before a complete triple. Keep every measured triple, including busy ones.
    pre = None
    for _ in range(idle_wait):
        before = cpu_ticks()
        time.sleep(1)
        pre = idle(before)
        if pre >= MIN_IDLE:
            break
    batch, answers = [], {}
    before = cpu_ticks()
    for mode in order(MODES, index):
        row, answers[mode] = sample(root, scratch / mode, mode, scenario, index)
        batch.append(row)
    during = idle(before)
    if not answers["stock"] == answers["interp"] == answers["tiered"]:
        raise RuntimeError("Unicode sweep differs from the stock oracle")
    print(f"{scenario} {index} matched {INPUTS} inputs, 11 true, idle {during}%", flush=True)
    return [dict(row, pre_idle=pre, idle=during, accepted=1) for row in batch]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", required=True, type=Path, help="clean pinned rust-analyzer checkout")
    parser.add_argument("--rounds", type=int, default=9, help="cold and prepared triples (default 9 each)")
    parser.add_argument("--idle-wait", type=int, default=0, help=f"seconds to wait for {MIN_IDLE}%% CPU idle per triple")
    parser.add_argument("--out", help="new directory for raw data, summary and host details, under an existing parent only you can write to")
    args = parser.parse_args()
    if platform.system() != "Darwin" or platform.machine() != "arm64" or min(args.rounds, args.idle_wait) < 0:
        parser.error("requires Apple Silicon and nonnegative rounds and wait")
    if args.out:
        try:
            args.out = create_output(args.out)
        except (OSError, argparse.ArgumentTypeError) as error:
            parser.error(str(error))

        def read(*cmd):
            return subprocess.check_output(cmd, text=True, cwd=ROOT).strip()

        info = dict(commit=read("git", "rev-parse", "HEAD"), source=cargo_external.RUST_ANALYZER["commit"],
                    rustc=read(RUSTC, "-vV"), cargo=read(CARGO, "-V"), zig=read("zig", "version"),
                    host=read("sw_vers"), cpu=read("sysctl", "-n", "machdep.cpu.brand_string"),
                    cpus=os.cpu_count(), target=TARGET, flags=FLAGS, threshold=THRESHOLD, rounds=args.rounds,
                    idle_wait=args.idle_wait, min_idle=MIN_IDLE,
                    sha256={str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in
                            (RUNNER, BIN.parent / "lib/libzrust_shim.dylib", ROOT / "build.zig.zon", ORACLE)})
        (args.out / "host.json").write_text(json.dumps(info, indent=2) + "\n")
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "rust-analyzer"
        cargo_external.create(root, args.source)
        for index in range(max(1, args.rounds)):
            with tempfile.TemporaryDirectory(dir=tmp) as scratch:
                rows.extend(group(root, Path(scratch), "cold", index, args.idle_wait))
                if args.rounds:
                    rows.extend(group(root, Path(scratch), "prepared", index, args.idle_wait))
                if args.out:
                    write_csv(args.out / "raw.csv", rows)
                    write_csv(args.out / "summary.csv", list(summarize(rows)))


if __name__ == "__main__":
    main()
