"""Measure complete Cargo edit sequences on Unix. See docs/perf/cargo.md."""
import argparse
import collections
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time

import backend_audit
import bench_tokio
from bench_tokio_incremental import counts
import cargo_external
import cargo_fixture
import target_size

ROOT = Path(__file__).resolve().parents[1]
# Forge v0.2.4's default stable plugin. Cross-frontend numbers vs ZRust's pinned
# nightly are diagnostic only; rank each tool against its own stock LLVM.
STABLE = "1.101.0"
GIB = 1024**3
FORGE_RELEASE = ("8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9", "v0.2.4")
# Independent SHA-256 of the Linux x86-64 v0.2.4 archive members we invoke.
FORGE_LINUX_X64 = {
    "bin/forge": "f982c54762543413cf9784b7291b111abfc2ea1e39a75e544b3251046317f450",
    "backend/librustc_codegen_forge.so": "8d08c4d2145bab071b6fc72d8cb377b1aa87792a4f81ae3c1101e8981c6f39d1",
}
# Independent SHA-256 of the macOS arm64 v0.2.4 archive members we invoke.
FORGE_MACOS_ARM64 = {
    "bin/forge": "6fc149f63db4baaa6396954d47472b768d2a2e77a5ee816458df3898a68f9b51",
    "backend/librustc_codegen_forge.dylib": "1952a53cef8b6be77f7d028bbef2affae9cf93bfffb502231a4ca5668c467fde",
}
# Historical T37 pin, kept so an old macOS v0.2.0 tree is still rejected by hash.
FORGE_MACOS_ARM64_V020 = {
    "bin/forge": "c86887921f09b6483533945a908d5934efc00e293037da102b6cc72492177906",
    "backend/librustc_codegen_forge.dylib": "043f9a98e17dcc913c08a1428507797ef8a827dbae4cc24a73f3776b9edcb797",
}


def command(*args):
    return subprocess.check_output(args, text=True).strip()


def disk(root):
    seen = set()
    logical = allocated = 0
    kinds = collections.Counter()
    for directory, _, files in os.walk(root):
        for name in files:
            path = os.path.join(directory, name)
            try:
                st = os.lstat(path)
            except FileNotFoundError:
                continue
            key = (st.st_dev, st.st_ino)
            if key in seen:
                continue
            seen.add(key)
            logical += st.st_size
            allocated += st.st_blocks * 512
            kinds[target_size.kind(path, name)] += st.st_size
    return dict(logical=logical, allocated=allocated, kinds=kinds)


def frontend(tool):
    return STABLE if tool in ("forge", "stable") else bench_tokio.NIGHTLY_TOOLCHAIN


def measure(argv, cwd, env, storage, log, sample_peak=False):
    # Walking the target every 25 ms competes with the build it times, more so on large
    # targets. Disk peaks therefore come from separate --peak runs, never from timed ones.
    stop = threading.Event()
    peaks = [disk(storage)["allocated"]] if sample_peak else []

    def sample():
        while not stop.wait(0.025):
            peaks.append(disk(storage)["allocated"])

    sampler = threading.Thread(target=sample)
    with log.open("wb") as output:
        if sample_peak:
            sampler.start()
        try:
            start = time.perf_counter_ns()
            with subprocess.Popen(argv, cwd=cwd, env=env, stdout=output, stderr=subprocess.STDOUT) as process:
                _, status, usage = os.wait4(process.pid, 0)
                elapsed = time.perf_counter_ns() - start
                process.returncode = os.waitstatus_to_exitcode(status)
        finally:
            stop.set()
            if sample_peak:
                sampler.join()
    total = disk(storage)
    row = dict(ms=elapsed / 1e6, rc=process.returncode, total=total, target=disk(storage / "target"),
               rss=usage.ru_maxrss * (1 if sys.platform == "darwin" else 1024))
    if sample_peak:
        row["peak"] = max(max(peaks), total["allocated"])
    return row


def setup(tool, args, root):
    rc = Path(bench_tokio.toolchain_rustc(frontend(tool)))
    cargo = rc.with_name("cargo")
    storage = root / "storage"
    storage.mkdir()
    # A version manager's shims (mise's `cc`, for one) look up their configuration under HOME, which is the
    # disposable storage here: a build script's link would fail on them. The real programs stay on PATH.
    path = [p for p in os.environ["PATH"].split(os.pathsep) if "/mise/shims" not in p]
    env = dict(PATH=os.pathsep.join([str(rc.parent), *path]), HOME=str(storage), TMPDIR=str(storage),
               RUSTUP_HOME=os.environ.get("RUSTUP_HOME", str(Path.home() / ".rustup")),
               RUSTUP_TOOLCHAIN=rc.parent.parent.name, CARGO_TARGET_DIR=str(storage / "target"),
               CARGO_HOME=str(root / "cargo"), CARGO_NET_OFFLINE="true", RUSTC=str(rc))
    if args.sdk:
        env["SDKROOT"] = args.sdk
    if tool in ("zrust", "base"):
        prefix = args.base if tool == "base" else ROOT / "zig-out"
        env.update(RUSTC=str(prefix / "bin/zrust-rustc"), ZRUST_RUSTC=str(rc),
                   ZRUST_BACKEND_AUDIT="1", ZRUST_INCREMENTAL="always",
                   ZRUST_CACHE_VERBOSE=str(root / "reuse"))
    if args.cross and tool in ("zrust", "base"):
        env["ZRUST_OBJECT_CACHE"] = str(storage / "objects")
        env["ZRUST_CRATE_CACHE"] = str(storage / "crates")
    if args.trace:
        env["CARGO_LOG"] = "cargo::util::rustc=trace"
        env["RUSTFLAGS"] = "-Ztime-passes"
    if tool == "forge":
        env.update(FORGE_HOME=str(storage / "forge"), FORGE_CARGO=str(cargo), FORGE_RUSTC=str(rc),
                   FORGE_BACKEND=str(forge_backend(args.forge)))
        cargo = args.forge / "bin/forge"
    return cargo, env


def forge_backend(root):
    """The default plugin next to `bin/forge` (`.so` on Linux, `.dylib` on macOS)."""
    suffix = ".dylib" if sys.platform == "darwin" else ".so"
    return root / "backend" / ("librustc_codegen_forge" + suffix)


def phases(text):
    result = []
    for line in text.splitlines():
        if not line.startswith("time:"):
            continue
        fields = line.split()
        if len(fields) >= 3 and fields[-1] in {
            "codegen_crate", "codegen_to_LLVM_IR", "link_binary", "run_linker", "link_crate", "link", "total"
        }:
            result.append([fields[1].rstrip(";"), fields[-1]])
    return result


def observe(log, reuse):
    text = log.read_text(errors="replace")
    entries = []
    artifacts = []
    for line in text.splitlines():
        if backend_audit.PREFIX in line and not line.startswith("{"):
            entries += backend_audit.read([line[line.index(backend_audit.PREFIX):]])
        if line.startswith("{"):
            obj = json.loads(line)
            if obj.get("reason") == "compiler-artifact" and not obj["fresh"]:
                artifacts.append(obj["target"]["name"])
    # Cargo replays stderr on fresh units. Cache lines go to a file only a live shim writes.
    active = bool(reuse.stat().st_size)
    if not artifacts:
        text = ""
    elif active and len(entries) > len(artifacts):
        # No way to match stderr to crates after a partial replay. Retain the
        # replay flag, and avoid treating the old provider totals as live.
        text = ""
    return dict(rebuilt=artifacts, audit=backend_audit.summarize(entries if active and len(entries) <= len(artifacts) else []),
                replay_possible=bool(entries and (not active or len(entries) > len(artifacts))),
                cache=counts(reuse), warnings=[s[:200] for s in text.splitlines() if "forge: warning:" in s],
                phases=phases(text))


def verify(binary, expected, env, root, external=False):
    start = time.perf_counter_ns()
    actual = subprocess.run([binary, "--version" if external else "7"], capture_output=True, env=env, cwd=root, timeout=10)
    runtime = (time.perf_counter_ns() - start) / 1e6
    if actual.returncode:
        raise RuntimeError(f"bad output: {actual.returncode} {actual.stdout!r}")
    if external:
        cargo_external.check_version(actual.stdout, expected)
    elif actual.stdout != f"{expected}\n".encode():
        raise RuntimeError(f"bad output: {actual.returncode} {actual.stdout!r}")
    stripped = root / "stripped"
    shutil.copyfile(binary, stripped)
    subprocess.run(["strip", stripped], check=True, capture_output=True)
    return dict(runtime_ms=runtime, binary=binary.stat().st_size, stripped=stripped.stat().st_size)


def breakpoint_resolved(listing, file, line, function=None):
    """Whether lldb's `breakpoint list` has a location of the breakpoint at `file:line`, in `function` when one is
    named. lldb gives a breakpoint with several locations as their count alone, without a file and a line."""
    at = re.compile(re.escape(f" at {file}:{line}") + r"(?:\D|$)")
    return any(at.search(entry) and (function is None or function in entry) for entry in listing.splitlines())


def trial(args, root, case, profile, tool, index):
    project = root / "project"
    external = case == "rust-analyzer"
    if external:
        cargo_external.create(project, args.project_src)
    else:
        cargo_fixture.create(project, case)
    cargo, env = setup(tool, args, root)
    storage = root / "storage"
    log = root / "log"
    reuse = root / "reuse"
    if external:
        # One registry for every trial, filled before the first is timed: the dependencies of a large workspace are
        # hundreds of crates, and fetching them is not what is measured.
        env["CARGO_HOME"] = str(args.out / "cargo-home")
        fetch_env = {**env, "CARGO_NET_OFFLINE": "false", "RUSTC": str(args.stock.with_name("rustc"))}
        subprocess.run([args.stock, "fetch", "--locked"], cwd=project, check=True, env=fetch_env, capture_output=True)
    elif case == "tokio":
        # Fetch and unpack before timing. Each tool sees the same lock and an empty target.
        fetch_env = {**env, "CARGO_NET_OFFLINE": "false", "RUSTC": str(args.stock.with_name("rustc"))}
        subprocess.run([args.stock, "fetch", "--locked"], cwd=project, check=True, env=fetch_env)
    else:
        subprocess.run([args.stock, "generate-lockfile", "--offline"], cwd=project, check=True,
                       env={**env, "RUSTC": str(args.stock.with_name("rustc"))}, capture_output=True)
    startup = measure([cargo, "--version"], project, env, storage, log)
    if startup["rc"]:
        raise RuntimeError(log.read_text()[-500:])
    common = ["--frozen", f"-j{args.jobs}"]
    if external:
        common += ["-p", cargo_external.RUST_ANALYZER["package"], "--bin", cargo_external.RUST_ANALYZER["binary"]]
    if tool == "forge" and not args.cross:
        common.append("--no-store")
    release = ["--release"] if profile == "release" else []
    steps = cargo_external.sequence(project, args.edits) if external else cargo_fixture.sequence(project, case)
    if args.cross:
        first = next(steps)
        steps = [first, ("second", *first[1:])]
    for step, expected, flags in steps:
        if step == "second":
            # Different absolute source and output paths, identical source bytes and store.
            if not args.same_sources:
                project = Path(shutil.copytree(project, root / "second"))
            env["CARGO_TARGET_DIR"] = str(storage / "second")
        reuse.write_text("")
        argv = [cargo, "build", *common, "--message-format=json-render-diagnostics", *release, *flags]
        row = measure(argv, project, env, storage, log, args.peak)
        if args.trace:
            shutil.copyfile(log, args.out / f"{tool}-{case}-{profile}-{index}-{step}.log")
        row.update(case=case, tool=tool, frontend=frontend(tool), profile=profile, step=step, round=index,
                   timed=not args.peak, startup_ms=startup["ms"],
                   **observe(log, reuse))
        if row["rc"]:
            print(tool, log.read_text()[-750:], file=sys.stderr)
            yield row
            return
        if step == "second":
            row["target"] = disk(storage / "second")
        target = storage / ("second" if step == "second" else "target")
        name = cargo_external.RUST_ANALYZER["binary"] if external else "probe"
        binary = target / ("release" if profile == "release" else "debug") / name
        if binary.resolve(strict=True) != binary or not binary.is_file():
            raise RuntimeError("expected a regular binary in the disposable target")
        row.update(verify(binary, expected, env, root, external))
        yield row
    if args.check and index == 0:
        if profile == "debug" and sys.platform == "darwin":
            file, line, function = cargo_external.RUST_ANALYZER["breakpoint"] if external else cargo_fixture.breakpoint(project)
            check = subprocess.run(["xcrun", "lldb", "-b", "-o", f"breakpoint set -f {file} -l {line}",
                                    "-o", "breakpoint list", str(binary)], capture_output=True, text=True, timeout=60)
            resolved = breakpoint_resolved(check.stdout, file, line, function)
            yield dict(case=case, tool=tool, profile=profile, step="breakpoint", round=index,
                       rc=int(check.returncode != 0 or not resolved), total={})
        for action, options in [("test", release), ("build", [] if release else ["--release"])]:
            reuse.write_text("")
            row = measure([cargo, action, *common, *options, "--message-format=json-render-diagnostics"],
                          project, env, storage, log)
            if row["rc"]:
                print(log.read_text()[-750:], file=sys.stderr)
            yield dict(case=case, tool=tool, profile=profile, step="test" if action == "test" else "switch",
                       round=index, **row, **observe(log, reuse))


def summary(rows):
    groups = collections.defaultdict(list)
    for row in rows:
        groups[tuple(row[k] for k in ("case", "profile", "tool", "step"))].append(row)
    for key, group in groups.items():
        result = dict(key=key, n=len(group), failures=sum(r["rc"] != 0 for r in group))
        if not result["failures"]:
            for name in ("ms", "startup_ms", "runtime_ms", "rss", "peak", "binary", "stripped", "allocated", "logical"):
                if name not in group[0] and name not in group[0]["total"]:
                    continue
                values = [r[name] if name in r else r["total"][name] for r in group]
                result[name] = [statistics.median(values), min(values), max(values)]
        yield result


def create_output(name):
    requested = Path(name)
    if ".." in requested.parts or not re.fullmatch(r"[A-Za-z0-9._-]+", requested.name):
        raise argparse.ArgumentTypeError("expected a new directory name without traversal")
    parent = requested.parent.resolve(strict=True)
    # Raw measurements are kept, so they belong in a durable directory of the user's. A parent
    # others can write to (such as /tmp) would let them swap the output between writes.
    info = parent.stat()
    if info.st_uid != os.getuid() or info.st_mode & 0o022:
        raise argparse.ArgumentTypeError("choose an existing parent only you can write to")
    destination = parent / requested.name
    destination.mkdir(mode=0o700, exist_ok=False)
    return destination


def verify_forge(root):
    """Refuse a Forge tree that is not the pinned v0.2.4 release this harness measures."""
    files = FORGE_LINUX_X64 if sys.platform.startswith("linux") else FORGE_MACOS_ARM64
    label = "Linux x86-64 Forge v0.2.4" if sys.platform.startswith("linux") else "arm64 Forge v0.2.4"
    for name, digest in files.items():
        path = root / name
        if (path.resolve() != path or not path.is_file()
                or hashlib.sha256(path.read_bytes()).hexdigest() != digest):
            raise ValueError(f"unexpected {label} payload: {name}")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", required=True)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--cases", nargs="+", default=["cli", "workspace"], choices=["cli", "workspace", "tokio", "large", "rust-analyzer"])
    parser.add_argument("--project-src", type=lambda p: Path(p).resolve(),
                        help="rust-analyzer checkout at the pinned commit, for --cases rust-analyzer")
    parser.add_argument("--edits", type=int, default=20, help="body edits per rust-analyzer trial")
    parser.add_argument("--jobs", type=int, default=2, help="cargo -j for every build")
    parser.add_argument("--profiles", nargs="+", default=["debug", "release"], choices=["debug", "release"])
    parser.add_argument("--tools", nargs="+", default=["nightly", "zrust"],
                        choices=["nightly", "zrust", "stable", "forge", "base"])
    for opt in ("forge", "base"):
        parser.add_argument("--" + opt, type=lambda p: Path(p).resolve())
    parser.add_argument("--trace", action="store_true")
    parser.add_argument("--cross", action="store_true", help="empty second target and shared local object store")
    parser.add_argument("--same-sources", action="store_true", help="with --cross, keep original absolute source paths")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--min-free-gib", type=float,
                        help="free space each trial requires (default 6, 12 for large); recorded in host.json")
    parser.add_argument("--peak", action="store_true",
                        help="sample allocated bytes every 25 ms; such rows are for disk peaks, not timings")
    args = parser.parse_args()
    if args.runs < 1 or any(t in args.tools and not getattr(args, t) for t in ("forge", "base")):
        parser.error("positive runs and paths for selected external tools required")
    if args.same_sources and not args.cross:
        parser.error("--same-sources requires --cross")
    if args.cross and (args.check or set(args.tools) - {"base", "zrust", "forge"}):
        parser.error("cross requires cache-capable tools without --check")
    if args.trace and set(args.tools) & {"forge", "stable"}:
        parser.error("trace requires nightly")
    if ("rust-analyzer" in args.cases) != bool(args.project_src) or args.edits < 1 or args.jobs < 1:
        parser.error("--project-src goes with --cases rust-analyzer; --edits and --jobs must be positive")
    args.sdk = bench_tokio.sdkroot()
    args.stock = Path(bench_tokio.toolchain_rustc(bench_tokio.NIGHTLY_TOOLCHAIN)).with_name("cargo")
    if args.forge:
        verify_forge(args.forge)
    if args.base:
        # --base runs whatever it names: accept only an installation the user built and owns.
        info = args.base.stat()
        driver = args.base / "bin/zrust-rustc"
        if (info.st_uid != os.getuid() or info.st_mode & 0o022 or driver.resolve() != driver
                or not driver.is_file() or not os.access(driver, os.X_OK)):
            parser.error("expected a built ZRust installation of your own")
    try:
        args.out = create_output(args.out)
    except (OSError, argparse.ArgumentTypeError) as error:
        parser.error(str(error))
    meta = dict(revision=command("git", "rev-parse", "HEAD"), host=command("uname", "-sm"),
                linker=command("ld", "-v") if sys.platform != "darwin" else
                subprocess.run(["ld", "-v"], text=True, capture_output=True).stderr.splitlines()[0], versions={}, tools={})
    for channel in [bench_tokio.NIGHTLY_TOOLCHAIN] + ([STABLE] if set(args.tools) & {"forge", "stable"} else []):
        rc = Path(bench_tokio.toolchain_rustc(channel))
        meta["versions"][channel] = [command(rc, "-vV"), command(rc.with_name("cargo"), "-Vv")]
    meta["command"] = dict(runs=args.runs, cases=args.cases, profiles=args.profiles, tools=args.tools,
                           cross=args.cross, same_sources=args.same_sources, trace=args.trace, check=args.check,
                           peak=args.peak, min_free_gib=args.min_free_gib, edits=args.edits, jobs=args.jobs)
    if args.project_src:
        meta["project"] = dict(name="rust-analyzer", commit=cargo_external.RUST_ANALYZER["commit"])
    # Tools on different rustc frontends cannot be ranked against each other: compare each with
    # the stock LLVM of its own frontend, and treat cross-frontend differences as diagnostic.
    meta["frontends"] = {tool: frontend(tool) for tool in args.tools}
    meta["direct_ranking"] = len(set(meta["frontends"].values())) == 1
    paths = [ROOT / "zig-out"]
    if args.base:
        paths.append(args.base)
    if args.forge:
        paths.append(args.forge)
        meta["forge"] = json.loads((args.forge / "manifest.json").read_text())
        if (meta["forge"]["git_sha"], meta["forge"]["version"]) != FORGE_RELEASE:
            parser.error(f"expected the pinned {FORGE_RELEASE[1]} release ({FORGE_RELEASE[0]})")
    for i, path in enumerate(paths):
        for subdir in ("bin", "lib", "backend"):
            for file in (path / subdir).glob("*"):
                if path == args.forge and file.name not in (
                    "forge", "librustc_codegen_forge.dylib", "librustc_codegen_forge.so",
                ):
                    continue
                if file.is_file() and not file.is_symlink():
                    meta["tools"][f"{i}/{subdir}/{file.name}"] = [file.stat().st_size, hashlib.sha256(file.read_bytes()).hexdigest()]
    (args.out / "host.json").write_text(json.dumps(meta, indent=2) + "\n")
    rows = []
    with (args.out / "raw.jsonl").open("x") as out:
        for case in args.cases:
            for profile in args.profiles:
                for i in range(args.runs):
                    offset = i % len(args.tools)
                    for tool in args.tools[offset:] + args.tools[:offset]:
                        with tempfile.TemporaryDirectory(prefix="zr-") as tmp:
                            root = Path(tmp).resolve()
                            floor = args.min_free_gib if args.min_free_gib is not None else dict(large=12).get(case, 6)
                            if case == "rust-analyzer":
                                floor = args.min_free_gib if args.min_free_gib is not None else 20
                            if shutil.disk_usage(root).free < floor * GIB:
                                raise SystemExit("insufficient free space for this workload")
                            for row in trial(args, root, case, profile, tool, i):
                                rows.append(row)
                                print(json.dumps(row, separators=(",", ":")), file=out, flush=True)
                    print(case, profile, i + 1, flush=True)
    (args.out / "summary.json").write_text(json.dumps(list(summary(rows))) + "\n")
    return int(any(r["rc"] for r in rows))


if __name__ == "__main__":
    sys.exit(main())
