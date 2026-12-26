#!/usr/bin/env python3
"""Clean-build benchmark of tokio's test targets: stock rustc against ZRust.

Every variant builds the same thing with the same Cargo, from an empty target directory:

    cargo test -p tokio --features full --lib --tests --no-run

and only the compiler Cargo runs differs (`RUSTC`):

* `stock`: the stable toolchain's rustc (LLVM backend), the baseline;
* `nightly`: the pinned nightly's rustc (LLVM backend): the same frontend ZRust runs on;
* `nightly-lines`: the same with `debug = "line-tables-only"`, which is all the debug info ZRust emits yet;
* `zrust`: the pinned nightly with ZRust as its code generator (`zig-out/bin/zrust-rustc`);
* `zrust-cores`: the same with a code generator thread per core for every crate, as before the jobserver was asked
  (`ZRUST_CODEGEN_THREADS`);
* `zrust-base`: another checkout of ZRust, built, named by `--base` (to compare a change with what it changes).
* `zrust-clean`: ZRust set up for a clean build (`docs/BENCH_TOKIO.md`, "Toward 15 s"): no incremental
  compilation (`CARGO_INCREMENTAL=0`, whose cache ZRust has no use for in a build from scratch) and, on macOS,
  `SDKROOT` set once, so rustc does not run `xcrun` for every link. The benchmark is unchanged: the same command,
  the same crates, the same debug info.
* `zrust-threads8`: `zrust-clean` with rustc's parallel frontend (`-Z threads=8`).
* `zrust-debug-speed`: `zrust-clean` without debug info and with the local symbols of the executables stripped
  (`-C debuginfo=0`, `-Wl,-S,-x`): a smaller, faster build that has no line numbers. Unwind tables stay: tests
  catch panics (`#[should_panic]`, `catch_unwind`), which needs them.
* `zrust-dynamic`: `zrust-debug-speed` with the test executables linked to `libstd` dynamically (`-C prefer-dynamic`):
  one copy of `std` instead of one per executable. Running them needs `std`'s dylib on the library path.

* `zrust-prebuilt`: `zrust-clean` with the dependencies prebuilt: Cargo's build directory (`CARGO_BUILD_BUILD_DIR`,
  where the intermediate artifacts go) is shared by every run of the variant, under `--out`, while the target
  directory is new each time. The first run fills it, untimed; before every timed run `cargo clean -p tokio` takes
  tokio out of it, so tokio, its tests and what depends on it are built again, and the crates from crates.io are not.
* `zrust-harness`: `zrust-clean` with tokio's tests built as a few crates (`scripts/single_harness.py`, written to
  `--out`): the integration tests as modules of 8 test crates instead of one crate per file, and tokio's unit tests
  as one more test crate of the same package, all in one Cargo. A test file is no longer a process of its own when
  the tests run, so this is opt-in.
* `zrust-jit`: `zrust-clean` in JIT mode (`docs/ZJIT.md`, "JIT mode"): the test executables are not linked;
  `zrust-jit-ld` keeps their objects and writes launchers that link them into memory with `zrust-jit` when they run.
  Opt-in, as debuggers and some process semantics differ.

The last six change what is built (the debug info, the frontend, the linking), so they are not the clean benchmark;
they are measured on their own.

The profile is Cargo's default `dev` one (incremental on, full debug info) unless a variant says otherwise. The
script records the wall time of the build, the CPU time of every process it ran (user plus system), the largest size the target directory reaches while it runs (sampled), its
final size and its number of files, and optionally runs every test binary. Sizes are SI megabytes of allocated disk
blocks (`du -sk` × 1024 / 10^6), the method of the earlier D2 benchmark.

Usage:
    scripts/bench_tokio.py --tokio ~/src/tokio --out ~/bench-out [--runs 2] [--test] [--base ~/zrust-main] [variant ...]
"""

from __future__ import annotations

import argparse
import csv
import json
import os
import re
import resource
import shutil
import statistics
import subprocess
import sys
import threading
import time
from datetime import datetime
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
# Where a checkout of ZRust keeps its rustc wrapper, newest first; `zrust-base` may be older than this one.
WRAPPERS = [Path("zig-out") / "bin" / "zrust-rustc", Path("scripts") / "zrust-rustc"]
ZRUST_DRIVER = REPO / "zig-out" / "bin" / "zrust"

STABLE_TOOLCHAIN = "1.100.0"
# The nightly ZRust's shim is built against; rust-toolchain.toml pins it.
NIGHTLY_TOOLCHAIN = "nightly-2026-11-24"

BUILD_ARGS = ["test", "-p", "tokio", "--features", "full", "--lib", "--tests", "--no-run"]
# The package directory, which Cargo runs test binaries in.
TOKIO_PACKAGE = "tokio"

BYTES_PER_KIB = 1024
BYTES_PER_MB = 1_000_000
GIB = 1024 * 1024 * 1024
# Stop when the disk has less than this left.
MIN_FREE_BYTES = 20 * GIB
# Stop when the output directory grows past this.
DEFAULT_CAP_BYTES = 50_000_000_000
SAMPLE_INTERVAL_S = 2.0
BUILD_TIMEOUT_S = 60 * 60
TEST_BINARY_TIMEOUT_S = 5 * 60

VARIANTS: dict[str, dict] = {
    "stock": {"label": f"stock rustc {STABLE_TOOLCHAIN}", "toolchain": STABLE_TOOLCHAIN, "zrust": False, "env": {}},
    "nightly": {"label": f"stock rustc {NIGHTLY_TOOLCHAIN}", "toolchain": NIGHTLY_TOOLCHAIN, "zrust": False, "env": {}},
    "nightly-lines": {
        "label": f"stock rustc {NIGHTLY_TOOLCHAIN}, line tables only",
        "toolchain": NIGHTLY_TOOLCHAIN,
        "zrust": False,
        "env": {"CARGO_PROFILE_DEV_DEBUG": "line-tables-only"},
    },
    "zrust": {"label": f"ZRust ({NIGHTLY_TOOLCHAIN} frontend)", "toolchain": NIGHTLY_TOOLCHAIN, "zrust": True, "env": {}},
    "zrust-cores": {
        "label": "ZRust, a code generator thread per core",
        "toolchain": NIGHTLY_TOOLCHAIN,
        "zrust": True,
        "env": {"ZRUST_CODEGEN_THREADS": str(os.cpu_count() or 1)},
    },
    "zrust-base": {"label": "ZRust, the --base checkout", "toolchain": NIGHTLY_TOOLCHAIN, "zrust": True, "base": True, "env": {}},
}
# What `zrust-debug-speed` adds to the flags: no debug info, and the linker drops the local symbols (`-x`) and the
# debug map (`-S`) of every executable it writes.
DEBUG_SPEED_RUSTFLAGS = "-C debuginfo=0 -C link-arg=-Wl,-S,-x"
CLEAN_ENV = {"CARGO_INCREMENTAL": "0"}
VARIANTS["zrust-clean"] = {"label": "ZRust, clean-build settings", "toolchain": NIGHTLY_TOOLCHAIN, "zrust": True, "sdkroot": True, "env": dict(CLEAN_ENV)}
VARIANTS["zrust-threads8"] = {
    "label": "ZRust, clean-build settings, -Z threads=8",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "env": {**CLEAN_ENV, "RUSTFLAGS": "-Z threads=8"},
}
VARIANTS["zrust-debug-speed"] = {
    "label": "ZRust, debug-speed (no debug info, no local symbols)",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "env": {**CLEAN_ENV, "RUSTFLAGS": DEBUG_SPEED_RUSTFLAGS},
}
VARIANTS["zrust-dynamic"] = {
    "label": "ZRust, debug-speed, std linked dynamically",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "env": {**CLEAN_ENV, "RUSTFLAGS": DEBUG_SPEED_RUSTFLAGS + " -C prefer-dynamic"},
}
VARIANTS["zrust-prebuilt"] = {
    "label": "ZRust, clean-build settings, dependencies prebuilt",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "prebuilt": True,
    "env": dict(CLEAN_ENV),
}
VARIANTS["zrust-harness"] = {
    "label": "ZRust, clean-build settings, one test harness",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "harness": True,
    "env": dict(CLEAN_ENV),
}
VARIANTS["zrust-jit"] = {
    "label": "ZRust, clean-build settings, JIT mode (no linking)",
    "toolchain": NIGHTLY_TOOLCHAIN,
    "zrust": True,
    "sdkroot": True,
    "jit": True,
    "env": dict(CLEAN_ENV),
}
DEFAULT_VARIANTS = ["stock", "nightly", "nightly-lines", "zrust"]
# What JIT mode (docs/ZJIT.md, "JIT mode") gives the target's crates: thread-locals through `__emutls_get_address`,
# which the runner provides; `std` as its dylib, which the runner loads; no debug info, as in the other speed
# variants (JIT mode works with it too); and `zrust-jit-ld` as the linker, which writes launchers. `--target` keeps build scripts and
# proc macros, which rustc and Cargo run themselves, out of it.
JIT_RUSTFLAGS = "-Z tls-model=emulated -C prefer-dynamic -C debuginfo=0"
JIT_LINKER = REPO / "zig-out" / "bin" / "zrust-jit-ld"
# What the harness variant builds, in the package `scripts/single_harness.py` writes: every test crate of it.
HARNESS_ARGS = ["test", "--tests", "--no-run"]
HARNESS_SCRIPT = REPO / "scripts" / "single_harness.py"


def sdkroot() -> str | None:
    """The SDK `xcrun` finds, asked once; rustc asks for it on every link unless `SDKROOT` is set."""
    if sys.platform != "darwin":
        return None
    result = subprocess.run(["xcrun", "--show-sdk-path"], text=True, capture_output=True)
    return result.stdout.strip() or None if result.returncode == 0 else None

FIELDS = [
    "variant", "label", "run", "build_s", "cpu_s", "build_rc", "peak_bytes", "final_bytes", "files",
    "test_binaries", "tests_passed", "tests_failed", "binaries_timed_out", "notes",
]


def now() -> str:
    return datetime.now().astimezone().isoformat(timespec="seconds")


def log(message: str) -> None:
    print(f"[{now()}] {message}", flush=True)


def du_bytes(path: Path) -> int:
    if not path.exists():
        return 0
    result = subprocess.run(["du", "-sk", str(path)], text=True, capture_output=True)
    if result.returncode != 0 or not result.stdout.strip():
        # A file removed while `du` walks the tree; the next sample sees the rest.
        return 0
    return int(result.stdout.split()[0]) * BYTES_PER_KIB


def free_bytes(path: Path) -> int:
    return shutil.disk_usage(path).free


def file_count(path: Path) -> int:
    return sum(len(files) for _, _, files in os.walk(path))


def toolchain_rustc(toolchain: str) -> str:
    return subprocess.run(["rustup", "which", "rustc", "--toolchain", toolchain], check=True, text=True, capture_output=True).stdout.strip()


def cargo_command() -> list[str]:
    # One Cargo for every variant, so that only the compiler differs.
    return ["rustup", "run", STABLE_TOOLCHAIN, "cargo"]


class Sampler(threading.Thread):
    """Samples the size of a directory until stopped, and stops the build when the disk or the cap runs out."""

    def __init__(self, target: Path, out: Path, cap_bytes: int, process: subprocess.Popen):
        super().__init__(daemon=True)
        self.target, self.out, self.cap_bytes, self.process = target, out, cap_bytes, process
        self.peak = 0
        self.aborted = ""
        self.stopping = threading.Event()

    def run(self) -> None:
        while not self.stopping.wait(SAMPLE_INTERVAL_S):
            self.peak = max(self.peak, du_bytes(self.target))
            if free_bytes(self.out) < MIN_FREE_BYTES:
                self.aborted = "less than 20 GiB free"
            elif du_bytes(self.out) > self.cap_bytes:
                self.aborted = f"output directory past {self.cap_bytes} bytes"
            if self.aborted:
                self.process.kill()
                return


def wrapper(repo: Path) -> Path | None:
    return next((repo / path for path in WRAPPERS if (repo / path).is_file()), None)


def children_cpu_s() -> float:
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def build_commands(variant: dict, tokio: Path, out: Path) -> list[tuple[list[str], Path]]:
    """The Cargo commands of a build of the variant, and the directories they run in."""
    if variant.get("harness"):
        return [(cargo_command() + HARNESS_ARGS, out / "harness")]
    if variant.get("jit"):
        return [(cargo_command() + BUILD_ARGS + ["--target", host_triple()], tokio)]
    return [(cargo_command() + BUILD_ARGS, tokio)]


def host_triple() -> str:
    """The host's target triple, which JIT mode names so that only the target's crates get its flags."""
    output = subprocess.run(["rustc", "-vV"], text=True, capture_output=True, check=True).stdout
    return next(line.split(": ", 1)[1] for line in output.splitlines() if line.startswith("host: "))


def prepare_prebuilt(variant: dict, rustc: str, tokio: Path, out: Path, name: str, cap_bytes: int) -> None:
    """Fills the shared build directory of `zrust-prebuilt` once, then takes tokio out of it before every run."""
    build_dir = out / f"build-dir-{name}"
    variant["env"]["CARGO_BUILD_BUILD_DIR"] = str(build_dir)
    if not build_dir.exists():
        log(f"prebuild {name}: the dependencies, untimed")
        warm = out / f"target-{name}-prebuild"
        build(variant, rustc, tokio, warm, out, cap_bytes, out / f"build-{name}-prebuild.log")
        shutil.rmtree(warm, ignore_errors=True)
    env = dict(os.environ, **variant["env"], RUSTC=rustc)
    subprocess.run(cargo_command() + ["clean", "-p", "tokio"], cwd=tokio, env=env, capture_output=True, check=True)


def build(variant: dict, rustc: str, tokio: Path, target: Path, out: Path, cap_bytes: int, log_path: Path) -> tuple[float, float, int, int, str]:
    env = dict(os.environ)
    env.update(variant["env"])
    if variant.get("sdkroot") and "SDKROOT" not in env:
        found = sdkroot()
        if found:
            env["SDKROOT"] = found
    env["CARGO_TARGET_DIR"] = str(target)
    env["RUSTC"] = rustc
    if variant.get("jit"):
        env["RUSTFLAGS"] = f"{JIT_RUSTFLAGS} -C linker={JIT_LINKER}"
    env.pop("RUSTC_WRAPPER", None)
    with log_path.open("w") as output:
        # Every process of the build is a descendant Cargo waits for, so its CPU time ends up in Cargo's.
        cpu_start = children_cpu_s()
        start = time.monotonic()
        rc = 0
        peak = 0
        aborted = ""
        for command, cwd in build_commands(variant, tokio, out):
            process = subprocess.Popen(command, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT)
            sampler = Sampler(target, out, cap_bytes, process)
            sampler.start()
            try:
                rc = process.wait(timeout=BUILD_TIMEOUT_S)
            except subprocess.TimeoutExpired:
                process.kill()
                rc = process.wait()
                sampler.aborted = sampler.aborted or "build timed out"
            sampler.stopping.set()
            sampler.join()
            peak = max(peak, sampler.peak)
            aborted = aborted or sampler.aborted
            if rc != 0:
                break
        elapsed = time.monotonic() - start
        cpu = children_cpu_s() - cpu_start
    return elapsed, cpu, rc, peak, aborted


def resolve_file(path: Path) -> Path | None:
    try:
        resolved = path.expanduser().resolve(strict=True)
    except (OSError, RuntimeError):
        return None
    return resolved if resolved.is_file() else None


def under_root(path: Path, root: Path) -> bool:
    try:
        path.relative_to(root)
        return True
    except ValueError:
        return False


def test_binaries(log_path: Path, target: Path) -> list[Path]:
    # Execute only files that still exist under this build's target directory. Cargo's log
    # names the executables; the paths themselves come from walking that directory.
    root = target.resolve()
    allowed: set[Path] = set()
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            path = resolve_file(Path(dirpath) / name)
            if path is not None and under_root(path, root) and os.access(path, os.X_OK):
                allowed.add(path)
    found: list[Path] = []
    for raw in re.findall(r"Executable [^(\n]* \((/[^)]+)\)", log_path.read_text()):
        reported = resolve_file(Path(raw))
        # Use the path produced by walking `target`, not the string from the log.
        for candidate in allowed:
            if reported is not None and candidate == reported:
                found.append(candidate)
                break
    return found


def run_tests(binaries: list[Path], tokio: Path, target: Path, log_path: Path) -> tuple[int, int, list[str]]:
    passed = failed = 0
    timed_out: list[str] = []
    env = dict(os.environ)
    cwd = (tokio / TOKIO_PACKAGE).resolve()
    root = target.resolve()
    env["CARGO_MANIFEST_DIR"] = str(cwd)
    with log_path.open("w") as output:
        for binary in binaries:
            resolved = resolve_file(binary)
            if resolved is None or not os.access(resolved, os.X_OK):
                continue
            try:
                # Rebuild the argv path from the trusted target directory, not from the log.
                executable = (root / resolved.relative_to(root)).resolve(strict=True)
            except (OSError, RuntimeError, ValueError):
                continue
            if executable != resolved or not executable.is_file():
                continue
            output.write(f"=== {executable}\n")
            output.flush()
            returncode = 0
            try:
                result = subprocess.run([executable], cwd=cwd, env=env, text=True, capture_output=True, timeout=TEST_BINARY_TIMEOUT_S, shell=False)
                returncode = result.returncode
                text = result.stdout + result.stderr
            except subprocess.TimeoutExpired as expired:
                timed_out.append(executable.name)
                text = (expired.stdout or b"").decode(errors="replace") if isinstance(expired.stdout, bytes) else (expired.stdout or "")
                text += "\n=== timed out\n"
            output.write(text)
            binary_failures = 0
            for match in re.finditer(r"test result: \w+\. (\d+) passed; (\d+) failed", text):
                passed += int(match.group(1))
                binary_failures += int(match.group(2))
            if returncode and not binary_failures:
                # A crash before the libtest summary is still a failed test execution.
                binary_failures = 1
                output.write(f"\n=== executable exited {returncode} without reported test failures\n")
            failed += binary_failures
    return passed, failed, timed_out


def megabytes(value: float) -> str:
    return f"{value / BYTES_PER_MB:,.1f}"


def percent(value: float, base: float) -> str:
    return f"{(value - base) / base * 100:+.1f}%" if base else "n/a"


def against(summary: list[tuple], first: str) -> tuple:
    """What the medians are compared with: those of the variant `first`, or nothing where none of its builds
    succeeded. Another variant in its place would be read as the one the table names."""
    return summary[0][1:] if summary and summary[0][0] == first else (0, 0, 0, 0)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("variants", nargs="*", default=DEFAULT_VARIANTS, help=f"any of {', '.join(VARIANTS)}")
    parser.add_argument("--tokio", type=Path, required=True, help="a clone of tokio")
    parser.add_argument("--out", type=Path, required=True, help="where target directories, logs and results go")
    parser.add_argument("--runs", type=int, default=1, help="clean builds per variant, interleaved")
    parser.add_argument("--test", action="store_true", help="run every test binary after the last build of a variant")
    parser.add_argument("--keep", action="store_true", help="keep the target directories")
    parser.add_argument("--cap-bytes", type=int, default=DEFAULT_CAP_BYTES)
    parser.add_argument("--base", type=Path, help="a built checkout of ZRust, for the variant zrust-base")
    args = parser.parse_args()

    unknown = [name for name in args.variants if name not in VARIANTS]
    if unknown:
        parser.error(f"unknown variants: {', '.join(unknown)}")
    tokio = args.tokio.expanduser().resolve()
    out = args.out.expanduser().resolve()
    out.mkdir(parents=True, exist_ok=True)
    if any(VARIANTS[name]["zrust"] for name in args.variants) and not ZRUST_DRIVER.is_file():
        log(f"build ZRust first: {ZRUST_DRIVER} is missing")
        return 2
    base = wrapper(args.base.expanduser().resolve()) if args.base else None
    if "zrust-base" in args.variants and base is None:
        parser.error("zrust-base needs --base, a built checkout of ZRust")
    rustcs = {
        name: str(base) if variant.get("base") else str(wrapper(REPO)) if variant["zrust"] else toolchain_rustc(variant["toolchain"])
        for name, variant in VARIANTS.items()
        if name in args.variants
    }
    if any(VARIANTS[name].get("harness") for name in args.variants):
        subprocess.run([sys.executable, str(HARNESS_SCRIPT), "--tokio", str(tokio), "--out", str(out / "harness")], check=True)
    head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=tokio, text=True, capture_output=True).stdout.strip()
    log(f"tokio {head}, variants {args.variants}, runs {args.runs}")

    rows: list[dict] = []
    for run in range(1, args.runs + 1):
        for name in args.variants:
            variant = VARIANTS[name]
            if free_bytes(out) < MIN_FREE_BYTES:
                log("stop: less than 20 GiB free")
                return 3
            target = out / f"target-{name}"
            # Only this script's own target directory, so every build starts clean.
            shutil.rmtree(target, ignore_errors=True)
            build_log = out / f"build-{name}-{run}.log"
            if variant.get("prebuilt"):
                prepare_prebuilt(variant, rustcs[name], tokio, out, name, args.cap_bytes)
            log(f"build {name} run {run}")
            elapsed, cpu, rc, peak, aborted = build(variant, rustcs[name], tokio, target, out, args.cap_bytes, build_log)
            final = du_bytes(target)
            row = {
                "variant": name, "label": variant["label"], "run": run, "build_s": f"{elapsed:.1f}", "cpu_s": f"{cpu:.1f}", "build_rc": rc,
                "peak_bytes": max(peak, final), "final_bytes": final, "files": file_count(target),
                "test_binaries": "", "tests_passed": "", "tests_failed": "", "binaries_timed_out": "", "notes": aborted,
            }
            if rc != 0 and not aborted:
                row["notes"] = " ".join(build_log.read_text().strip().splitlines()[-3:])[:300]
            if args.test and run == args.runs and rc == 0:
                binaries = test_binaries(build_log, target)
                log(f"test {name}: {len(binaries)} binaries")
                passed, failed, timed_out = run_tests(binaries, tokio, target, out / f"test-{name}.log")
                row.update(test_binaries=len(binaries), tests_passed=passed, tests_failed=failed, binaries_timed_out=" ".join(timed_out))
            log(f"{name} run {run}: {elapsed:.1f} s, CPU {cpu:.1f} s, rc {rc}, peak {megabytes(row['peak_bytes'])} MB, final {megabytes(final)} MB")
            rows.append(row)
            if not args.keep:
                shutil.rmtree(target, ignore_errors=True)

    csv_path = out / "bench_tokio.csv"
    with csv_path.open("w", newline="") as file:
        writer = csv.DictWriter(file, fieldnames=FIELDS)
        writer.writeheader()
        writer.writerows(rows)
    (out / "bench_tokio.json").write_text(json.dumps({"time": now(), "tokio": head, "rows": rows}, indent=2))

    # Medians per variant, against the first variant.
    summary = []
    for name in args.variants:
        mine = [row for row in rows if row["variant"] == name and row["build_rc"] == 0]
        if not mine:
            continue
        summary.append((
            name,
            statistics.median(float(row["build_s"]) for row in mine),
            statistics.median(float(row["cpu_s"]) for row in mine),
            statistics.median(row["peak_bytes"] for row in mine),
            statistics.median(row["final_bytes"] for row in mine),
        ))
    if summary:
        base_s, base_cpu, base_peak, _ = against(summary, args.variants[0])
        print("\n| variant | build, s | vs first | CPU, s | vs first | peak target, MB | vs first | final target, MB |")
        print("| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |")
        for name, build_s, cpu, peak, final in summary:
            print(
                f"| {VARIANTS[name]['label']} | {build_s:.1f} | {percent(build_s, base_s)} | {cpu:.1f} | {percent(cpu, base_cpu)} "
                f"| {megabytes(peak)} | {percent(peak, base_peak)} | {megabytes(final)} |"
            )
    log(f"results in {csv_path}")
    return int(any(row["build_rc"] or row["tests_failed"] or row["binaries_timed_out"] for row in rows))


if __name__ == "__main__":
    sys.exit(main())
