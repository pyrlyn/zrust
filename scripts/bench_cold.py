"""Time cold starts of a pinned rust-analyzer through a checked editor response on Apple Silicon.

Every row starts in a fresh checkout with an empty target. See docs/perf/cold-start.md."""
import argparse
import csv
import json
import math
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import time

import bench_cargo
import bench_lsp
from bench_tokio import sdkroot
import cargo_external

ROOT = Path(__file__).resolve().parents[1]

BREAKDOWN_FIELDS = ("mode", "package", "version", "kind", "start", "duration", "frontend", "codegen")

# Cargo's wrapper of one instrumented run: what rustc was asked for, and what each of its passes took.
PHASES_WRAPPER = bench_lsp.WRAPPER.replace(
    'exec "$@" 2> ', 'printf "%s\\n" "$@" > "$LIVE/$$.args"\nexec "$@" -Ztime-passes 2> ')
# In place of zrust-codegen in that run: it measures the processor time of the code generator alone.
CODEGEN_WRAPPER = """#!/bin/sh
exec /usr/bin/time -a -p -o "$LIVE/codegen-time" "$0.real" "$@"
"""
PASS = re.compile(r"^time:\s+([0-9.]+); rss:.*\t(\w+)$", re.M)
PASSES = {"macro_expand_crate": "expand", "resolve_crate": "resolve", "coherence_checking": "analysis",
          "type_check_crate": "analysis", "MIR_checking": "analysis", "monomorphization_collector_graph_walk": "mono",
          "zrust_collect_ahead": "mono", "partition_and_assert_distinct_symbols": "mono",
          "generate_crate_metadata": "metadata", "codegen_crate": "codegen", "link": "link", "serialize_dep_graph": "incremental",
          "incr_comp_finalize_session_directory": "incremental", "total": "total"}
PHASE_FIELDS = ("mode", "scenario", "units", "compilations", *dict.fromkeys(PASSES.values()))

# The scenarios that start from a prepared set (docs/CARGO_SETS.md), and how each set is made.
SETS = {"external": ["--external"], "crates": []}
# Edits below most of the workspace, and a changed third-party package. They start from the set of `crates`.
EDITS = {"hir-ty": "private", "hir-ty-api": "hir-ty-api", "hir-ty-line": "line", "dependency": "dependency"}
# The control: the edit of the row before it once more, in a new checkout and with the target that row left.
CONTROL = "ready"
# rustc -Ztime-passes is a nightly flag. Forge and stock stable use stable rustc.
TIME_PASSES_MODES = ("nightly", "current", "jit")


def percentile(values, share):
    """The nearest-rank percentile: an observation, never a value between two."""
    ordered = sorted(values)
    return ordered[max(0, -(-len(ordered) * share // 100) - 1)]


def summarize(rows):
    groups = {}
    for row in rows:
        groups.setdefault((row["scenario"], row["mode"]), []).append(row)
    # Every scenario and mode runs once in each round. A missing or repeated run is not a result.
    rounds = {key: sorted(int(r["round"]) for r in group) for key, group in groups.items()}
    if len({tuple(found) for found in rounds.values()}) > 1 or any(len(found) != len(set(found)) for found in rounds.values()):
        raise ValueError(f"rounds differ between scenarios and modes, a run is missing or repeated: {rounds}")
    return [dict(scenario=scenario, mode=mode, runs=len(group), rustc=sorted({r["rustc"] for r in group}),
                 **{f"{name}_{label}": round(value, 3) for name in ("build", "total")
                    for label, value in (("median", statistics.median(r[name] for r in group)),
                                         ("p95", percentile([r[name] for r in group], 95)))})
            for (scenario, mode), group in groups.items()]


def order(modes, index):
    """Rotates the modes, so that no mode always runs on the caches the same other one left."""
    index %= len(modes)
    return modes[index:] + modes[:index]


def checkout(out, mode, keep_target=False):
    """A new checkout at the same path: new files with new modification times, and no target directory."""
    root = out / mode
    kept = out / "kept-target"
    if keep_target:
        (root / "target").rename(kept)
    if root.exists():
        shutil.rmtree(root)
    # Not copy2: it would keep the old modification times.
    shutil.copytree(out / "snapshot", root, copy_function=shutil.copy)
    if keep_target:
        kept.rename(root / "target")
    return root


def units(html, *, with_raw=False):
    """The units of a Cargo --timings report and, optionally, the embedded JSON text."""
    start = html.index("const UNIT_DATA = ") + len("const UNIT_DATA = ")
    data, end = json.JSONDecoder().raw_decode(html, start)
    if not isinstance(data, list):
        raise ValueError("Cargo UNIT_DATA must be a list")
    return (data, html[start:end]) if with_raw else data


def timing_data(report, retained=None):
    if retained is None:
        return units(report.read_text(encoding="utf-8"))
    original = report.read_bytes()
    retained.mkdir(parents=True)
    (retained / "cargo-timing.html").write_bytes(original)
    data, raw = units(original.decode("utf-8"), with_raw=True)
    (retained / "unit-data.json").write_bytes(raw.encode("utf-8"))
    return data


def unblocking_edges(producer):
    """Yield dependent IDs, release kinds, and Cargo-report offsets from producer start."""
    duration = producer["duration"]
    try:
        frontend = dict(producer.get("sections") or []).get("frontend")
        end = None if frontend is None else frontend.get("end")
    except (TypeError, ValueError, AttributeError):
        end, source = None, "invalid_frontend"
    else:
        if end is None:
            source = "missing_frontend"
        elif type(end) not in (int, float) or not math.isfinite(end) or not 0 <= end <= duration:
            end, source = None, "invalid_frontend"
        else:
            source = "cargo_frontend_end"
    for dependent in producer.get("unblocked_units", []):
        yield dependent, "full", duration, "unit_end"
    for dependent in producer.get("unblocked_rmeta_units", []):
        yield dependent, "rmeta", end, source


def path_offset(producer, offset):
    # This is Cargo's fallback for ranking when frontend timing is not recorded.
    return producer["duration"] if offset is None else offset


def critical_path(data):
    """The chain of units that ends last, each waiting for the one before it (its metadata or all of it)."""
    if not data:
        raise ValueError("Cargo UNIT_DATA contains no timed units")
    by_index = {unit["i"]: unit for unit in data}
    waits = {}
    for unit in data:
        for dependent, _, offset, _ in unblocking_edges(unit):
            ready = unit["start"] + path_offset(unit, offset)
            waits.setdefault(dependent, []).append((ready, unit["i"]))
    unit = max(data, key=lambda unit: unit["start"] + unit["duration"])
    chain = [unit]
    seen = {unit["i"]}
    while unit["i"] in waits:
        index = max(waits[unit["i"]])[1]
        if index in seen:
            raise ValueError("cyclic Cargo timing unblocking edges")
        seen.add(index)
        unit = by_index[index]
        chain.append(unit)
    return chain[::-1]


def critical_edges(chain):
    """Report the observed release-to-start gap and distinguish it from concurrent execution."""
    def identity(unit):
        return {key: unit[key] for key in ("i", "name", "version", "mode", "target")}

    result = []
    for producer, dependent in zip(chain, chain[1:]):
        choices = [edge for edge in unblocking_edges(producer) if edge[0] == dependent["i"]]
        _, release, offset, source = max(choices, key=lambda edge: path_offset(producer, edge[2]))
        start = producer["start"]
        finish = start + producer["duration"]
        dep_start = dependent["start"]
        dep_finish = dep_start + dependent["duration"]
        milestone = None if offset is None else round(start + offset, 9)
        gap = None if milestone is None else round(dep_start - milestone, 9)
        result.append(dict(
            producer=identity(producer), dependent=identity(dependent), release=release,
            milestone_source=source, producer_start_s=start, producer_finish_s=finish,
            producer_milestone_s=milestone, dependent_start_s=dep_start,
            scheduler_slack_s=gap if gap is not None and gap >= 0 else None,
            release_overlap_s=None if gap is None else max(0, -gap),
            execution_overlap_s=round(max(0, min(finish, dep_finish) - max(start, dep_start)), 9),
        ))
    return result


def breakdown(mode, data):
    def elapsed(unit, name):
        try:
            section = dict(unit.get("sections") or [])[name]
            duration = section["end"] - section["start"]
        except (KeyError, TypeError, ValueError):
            return ""
        return round(duration, 3) if math.isfinite(duration) and duration >= 0 else ""

    return [dict(mode=mode, package=unit["name"], version=unit["version"],
                 kind=(unit["mode"] + unit["target"]).strip(), start=unit["start"], duration=unit["duration"],
                 **{name: elapsed(unit, name) for name in ("frontend", "codegen")})
            for unit in data]


def prepare_sets(out, mode, config, sets=SETS):
    """Makes the sets of the unedited checkout, timed apart from the rows that use them."""
    cmd, env, _ = config
    rows = []
    for scenario, flags in sets.items():
        root = checkout(out, mode)
        store = out / f"{mode}-sets-{scenario}"
        live = out / f"{mode}-prepare-{scenario}"
        live.mkdir()
        start = time.perf_counter()
        with (live / "cargo").open("wb") as log:
            subprocess.run([*cmd[:2], "prepare", *flags, *cmd[3:]], cwd=root, stdout=log, stderr=log, check=True,
                           env=dict(env, LIVE=str(live), ZRUST_CARGO_SETS=str(store)))
        took = time.perf_counter() - start
        files = [path.stat().st_size for path in store.rglob("*") if path.is_file()]
        rows.append(dict(mode=mode, scenario=scenario, seconds=round(took, 3), files=len(files), bytes=sum(files)))
        shutil.rmtree(root)
    return rows


def installed(log):
    """Seconds it took to put a prepared set in place, or None when the build used none."""
    found = re.search(r"prepared Cargo set \S+: \d+ files in (\d+) ms", log)
    return int(found[1]) / 1000 if found else None


def change_dependency(root, out, cargo_home):
    """Another source for one third-party package: the lockfile changes, as it does with a new version."""
    name, version = bench_lsp.CONFIG["dependency"]
    # Outside of the checkout, where it would become a member of the workspace.
    changed = out / "changed" / name
    if not changed.exists():
        source, = Path(cargo_home).glob(f"registry/src/*/{name}-{version}")
        shutil.copytree(source, changed)
        library = changed / "src/lib.rs"
        library.write_text(library.read_text() + "\n#[allow(dead_code)]\nfn zrust_bench() -> u32 {\n    73\n}\n")
    manifest, lock = root / "Cargo.toml", root / "Cargo.lock"
    section = "[patch.'crates-io']\n"
    if manifest.read_text().count(section) != 1:
        raise ValueError(f"{manifest} no longer has one {section.strip()}")
    manifest.write_text(manifest.read_text().replace(section, f'{section}{name} = {{ path = "{changed}" }}\n'))
    text, count = re.subn(rf'(name = "{name}"\nversion = "{re.escape(version)}"\n)source = .*\nchecksum = .*\n', r"\1",
                          lock.read_text())
    if count != 1:
        raise ValueError(f"Cargo.lock no longer has {name} {version}")
    lock.write_text(text)


def extra_config(out, mode, forge, jobs):
    """Stock stable Cargo, or Forge wrapping it. Nightly already comes from bench_lsp.config."""
    rc = Path(bench_lsp.toolchain_rustc(bench_cargo.STABLE))
    cargo = rc.with_name("cargo")
    cmd = [cargo, "build", "--offline", "--locked", f"-j{jobs}",
           "-p", bench_lsp.CONFIG["package"], "--bin", bench_lsp.CONFIG["binary"]]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST", "FORGE_"))}
    path = [p for p in env.get("PATH", "").split(os.pathsep) if "/mise/shims" not in p]
    env.update(RUSTC=str(rc), RUSTC_WRAPPER=str(out / "wrapper"), CARGO_INCREMENTAL="1",
               PATH=os.pathsep.join([str(rc.parent), *path]),
               CARGO_HOME=os.environ.get("CARGO_HOME", str(Path.home() / ".cargo")),
               RUSTUP_HOME=os.environ.get("RUSTUP_HOME", str(Path.home() / ".rustup")),
               RUSTUP_TOOLCHAIN=bench_cargo.STABLE)
    if sdk := sdkroot():
        env["SDKROOT"] = sdk
    target = out / mode / "target"
    env["CARGO_TARGET_DIR"] = str(target)
    env["CARGO_BUILD_BUILD_DIR"] = str(target)
    if mode == "forge":
        # FORGE_RUSTC must be a real rustc: Forge replaces RUSTC_WRAPPER and probes `$FORGE_RUSTC -vV`.
        env.update(FORGE_CARGO=str(cargo), FORGE_RUSTC=str(rc),
                   FORGE_BACKEND=str(bench_cargo.forge_backend(forge)),
                   FORGE_POWER="max", FORGE_SCHEDULER="0", FORGE_JOBS=str(jobs))
        cmd = [forge / "bin/forge", *cmd[1:], "--no-store"]
    return cmd, env, target / "debug" / bench_lsp.CONFIG["binary"]


def record_host(out, args, modes):
    """What the run used, so the results note does not have to reconstruct it."""
    info = dict(revision=subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip(),
                host=subprocess.check_output(["uname", "-sm"], text=True).strip(),
                python=sys.version.split()[0], modes=modes, rounds=args.rounds, jobs=args.jobs,
                scenarios=args.scenarios, keep_timings=bool(args.keep_timings),
                command=["mise", "run", "bench-cold", "--", *[a for a in sys.argv[1:]]])
    if sys.platform == "darwin":
        for key, flag in (("cpu", "machdep.cpu.brand_string"), ("ncpu", "hw.ncpu"), ("memsize", "hw.memsize")):
            try:
                info[key] = subprocess.check_output(["sysctl", "-n", flag], text=True).strip()
            except subprocess.CalledProcessError:
                pass
        try:
            info["macos"] = subprocess.check_output(["sw_vers", "-productVersion"], text=True).strip()
        except subprocess.CalledProcessError:
            pass
    versions = {}
    for channel in [bench_lsp.NIGHTLY_TOOLCHAIN] + ([bench_cargo.STABLE] if args.forge else []):
        rc = Path(bench_lsp.toolchain_rustc(channel))
        versions[channel] = [subprocess.check_output([rc, "-vV"], text=True).strip(),
                             subprocess.check_output([rc.with_name("cargo"), "-V"], text=True).strip()]
    info["versions"] = versions
    if args.forge:
        info["forge"] = json.loads((args.forge / "manifest.json").read_text())
        info["forge_version"] = subprocess.check_output([args.forge / "bin/forge", "--version"], text=True).strip()
    (out / "host.json").write_text(json.dumps(info, indent=2) + "\n")


def sample(out, mode, scenario, index, config, timings=False):
    cmd, env, binary = config
    name = f"{mode}-{scenario}-{index}" + ("-timings" if timings else "")
    live = out / name
    live.mkdir()
    env = dict(env, LIVE=str(live))
    if mode == "forge":
        home = live / "forge-home"
        home.mkdir()
        env["FORGE_HOME"] = str(home)
    store = "crates" if scenario in EDITS else scenario if scenario in SETS else None
    if store:
        env["ZRUST_CARGO_SETS"] = str(out / f"{mode}-sets-{store}")
    root = checkout(out, mode, keep_target=scenario == CONTROL)
    step = EDITS.get(scenario, "body")
    marker = bench_lsp.edit(root, out / "snapshot", step, index)
    if step == "dependency":
        change_dependency(root, out, env["CARGO_HOME"])
    with (live / "cargo").open("wb") as log:
        start = time.perf_counter()
        subprocess.run([*cmd, "--timings"] if timings else cmd, cwd=root, env=env, stdout=log, stderr=log, check=True)
        built = time.perf_counter()
        if "zrust-*" in binary.parts:
            binary, = root.glob(str(binary.relative_to(root)))
        symbol = "probe_" + name.replace("-", "_")
        init, request, end, version = bench_lsp.probe(binary, out / "editor", marker, symbol, live / "editor")
    install = installed((live / "cargo").read_text(errors="replace"))
    # Whether a changed dependency loses the set is what its row reports.
    if (install is not None) != bool(store) and step != "dependency":
        raise RuntimeError(f"{name}: {'no' if install is None else 'a'} prepared set was used, see {live / 'cargo'}")
    account = bench_lsp.account(live, mode, "noop" if scenario == CONTROL else "cold")
    row = dict(mode=mode, scenario=scenario, round=index, install=install or 0,
               build=built - start, init=init, request=request, total=end - start, version=version, **account)
    return row, root, binary


def passes(text):
    """Seconds by phase of one compilation. rustc collects what to generate inside whichever of the metadata and code
    generation comes first, which is reported after it: that time is taken out of the pass around it."""
    phases = dict.fromkeys(PASSES.values(), 0.0)
    inner = 0.0
    for seconds, name in PASS.findall(text):
        phase = PASSES.get(name)
        if not phase:
            continue
        value = float(seconds)
        if phase == "mono":
            inner += value
        elif phase in ("metadata", "codegen"):
            value, inner = value - inner, 0.0
        phases[phase] += value
    return phases


def unit_kind(args, native):
    """Which part of the graph a compilation belongs to, from rustc's arguments. Without a target of its own, as the
    stock build runs, host libraries are not told from the program's."""
    values = dict(zip(args, args[1:]))
    if values.get("--crate-name", "").startswith("build_script_"):
        return "build scripts"
    if values.get("--crate-type") == "proc-macro":
        return "proc macros"
    if native and "--target" not in args:
        return "host libraries"
    # Cargo silences the lints of packages from outside the workspace.
    if "--cap-lints" in args:
        return "third-party crates"
    return "program" if values.get("--crate-type") == "bin" else "workspace crates"


def instrument(out, mode, scenario, config):
    """One build with the passes of every compilation timed. Its wall time is not comparable with the rows."""
    cmd, env, _ = config
    live = out / f"{mode}-{scenario}-phases"
    live.mkdir()
    env = dict(env, LIVE=str(live))
    if scenario in SETS:
        env["ZRUST_CARGO_SETS"] = str(out / f"{mode}-sets-{scenario}")
    elif mode in bench_lsp.ZRUST_MODES:
        # An installation of its own, which no prepared set knows.
        tools = Path(cmd[0]).parent
        shutil.copytree(tools.parent, live / "installation")
        codegen = live / "installation/bin/zrust-codegen"
        codegen.rename(codegen.with_suffix(".real"))
        codegen.write_text(CODEGEN_WRAPPER)
        codegen.chmod(0o700)
        cmd = [codegen.with_name("zrust"), *cmd[1:]]
        env["RUSTC"] = str(codegen.with_name("zrust-rustc"))
    root = checkout(out, mode)
    # In place of the usual wrapper: its path is an input of a prepared set, what is in it is not.
    wrapper = out / "wrapper"
    wrapper.write_text(PHASES_WRAPPER)
    try:
        with (live / "cargo").open("wb") as log:
            subprocess.run(cmd, cwd=root, stdout=log, stderr=log, check=True, env=env)
    finally:
        wrapper.write_text(bench_lsp.WRAPPER)
    shutil.rmtree(root)
    groups = {}
    # A probe of a build script has arguments but no log of a compilation.
    for path in live.glob("*.log"):
        kind = unit_kind(path.with_suffix(".args").read_text().splitlines(), mode in bench_lsp.ZRUST_MODES)
        groups.setdefault(kind, []).append(passes(path.read_text(errors="replace")))
    rows = [dict(mode=mode, scenario=scenario, units=kind, compilations=len(group),
                 **{phase: round(sum(p[phase] for p in group), 3) for phase in dict.fromkeys(PASSES.values())})
            for kind, group in sorted(groups.items())]
    times = live / "codegen-time"
    cpu = sum(float(v) for v in re.findall(r"^(?:user|sys) ([0-9.]+)$", times.read_text(), re.M)) if times.exists() else None
    return rows, cpu


def bound(out, config, rounds):
    """The least a build through this rustc can take: `cargo check` generates and links nothing but the host tools.
    Timed from nothing, with every unit from outside the workspace in place, and with all but the edited package's."""
    cmd, env, _ = config
    cmd = [cmd[0], "check", *cmd[2:], "--target", bench_lsp.TARGET]
    rows = []
    for index in range(1, rounds + 1):
        for jobs in order([1, 8], index - 1):
            root = checkout(out, "nightly")
            live = out / f"check-{jobs}-{index}"
            live.mkdir()
            env = dict(env, LIVE=str(live), RUSTFLAGS=f"-Zunstable-options --jobs-frontend={jobs}")
            listed = subprocess.check_output([cmd[0], "metadata", "--offline", "--locked", "--no-deps", "--format-version=1"], cwd=root, env=env)
            own = {package["name"] for package in json.loads(listed)["packages"]}
            # What is removed after each: the units the next one compiles.
            for scenario, removed in (("sources", own), ("external", {bench_lsp.CONFIG["package"]}), ("crates", set())):
                with (live / scenario).open("wb") as log:
                    start = time.perf_counter()
                    subprocess.run(cmd, cwd=root, env=env, stdout=log, stderr=log, check=True)
                rows.append(dict(scenario=scenario, jobs_frontend=jobs, round=index, seconds=round(time.perf_counter() - start, 3)))
                for profile in (root / "target/debug", root / "target" / bench_lsp.TARGET / "debug"):
                    shutil.rmtree(profile / "incremental", ignore_errors=True)
                    for name in removed:
                        shutil.rmtree(profile / "build" / name, ignore_errors=True)
            shutil.rmtree(root)
    return rows


def workspace(out, root, binary, marker, options):
    """The first definition across files of the real workspace, and when the server says it is fully ready."""
    target = Path("crates/rust-analyzer/src/version.rs")
    lines = (root / target).read_text().splitlines()
    line, = [i for i, text in enumerate(lines) if text.startswith("pub const fn version()")]
    env = dict(os.environ, PROBE_SERVER=str(binary), PROBE_ROOT=root.as_uri(), PROBE_VERSION="0.0.0" + marker,
               PROBE_LOG=str(out / "workspace.log"), PROBE_FILE="crates/rust-analyzer/src/bin/main.rs",
               PROBE_TARGET=str(target), PROBE_LINE=str(line), PROBE_TIMEOUT="600", CARGO_NET_OFFLINE="true",
               PROBE_OPTIONS=json.dumps(options), CARGO_TARGET_DIR=str(out / "workspace-target"))
    script = Path(__file__).resolve().with_name("lsp_workspace.vim")
    done = subprocess.run(["vim", "-Nu", "NONE", "-i", "NONE", "-n", "-es", "-S", script], cwd=root, env=env,
                          stdout=subprocess.PIPE, check=True, timeout=1300)
    result = {}
    for text in done.stdout.decode().splitlines():
        result.update(json.loads(text))
    return result


def write(path, rows, fields=None):
    with path.open("w") as stream:
        writer = csv.DictWriter(stream, fieldnames=fields or rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True, help="a clean rust-analyzer at the pinned commit")
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"), help="the ZRust installation to measure")
    parser.add_argument("--base", type=Path, help="another ZRust installation to alternate with")
    parser.add_argument("--forge", type=Path, help="Forge v0.2.4 tree: adds forge and stock stable to the sources rotation")
    parser.add_argument("--jobs", type=int, default=16, help="cargo -j for every build (16 in the Apple Silicon procedure)")
    parser.add_argument("--out", type=Path, required=True, help="a directory to create")
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--scenarios", default="sources", type=lambda text: text.split(","),
                        help=f"of sources, {', '.join([*SETS, *EDITS])} and {CONTROL}, separated by commas; {CONTROL} follows crates")
    parser.add_argument("--keep-timings", action="store_true",
                        help="retain the untimed sources build's Cargo HTML, raw UNIT_DATA and critical edges")
    parser.add_argument("--bound", type=int, default=0, metavar="ROUNDS", help="also time the frontend alone")
    parser.add_argument("--workspace", type=int, default=0, metavar="ROUNDS",
                        help="also time a definition in the real workspace (minutes for each)")
    args = parser.parse_args()
    if args.keep_timings and "sources" not in args.scenarios:
        parser.error("--keep-timings requires the sources scenario")
    if args.jobs < 1:
        parser.error("--jobs must be positive")
    if args.forge:
        args.forge = args.forge.resolve()
        bench_cargo.verify_forge(args.forge)
        meta = json.loads((args.forge / "manifest.json").read_text())
        if (meta["git_sha"], meta["version"]) != bench_cargo.FORGE_RELEASE:
            parser.error(f"expected the pinned {bench_cargo.FORGE_RELEASE[1]} release ({bench_cargo.FORGE_RELEASE[0]})")
    out = args.out.resolve()
    out.mkdir()
    bench_lsp.prepare(out, args.checkout, args.prefix, args.base or args.prefix)
    # Not "base": a checkout has the name of its mode, and that directory is the base installation.
    modes = ["nightly", *(["current"] if args.base else []), "jit"]
    if args.forge:
        modes += ["forge", "stable"]
        snapshot = out / "snapshot"
        if snapshot.exists():
            for mode in ("forge", "stable"):
                if not (out / mode).exists():
                    shutil.copytree(snapshot, out / mode)
    configs = {}
    for mode in modes:
        if mode in ("forge", "stable"):
            configs[mode] = extra_config(out, mode, args.forge, args.jobs)
        else:
            configs[mode] = bench_lsp.config(out, mode, native=mode != "nightly", jobs=args.jobs)
    record_host(out, args, modes)
    rows, details, prepared = [], [], []
    # Prepared sets are ZRust-only. Stock nightly, Forge and stable compile from sources.
    runs = [(mode, scenario) for scenario in args.scenarios for mode in modes
            if scenario != CONTROL and (scenario not in {**SETS, **EDITS} or mode in bench_lsp.ZRUST_MODES)]
    for mode in modes:
        if any(m == mode and scenario in {**SETS, **EDITS} for m, scenario in runs):
            prepared += prepare_sets(out, mode, configs[mode])
            write(out / "prepared.csv", prepared)
    for index in range(1, args.rounds + 1):
        for mode, scenario in order(runs, index - 1):
            for step in (scenario, CONTROL) if scenario == "crates" and CONTROL in args.scenarios else (scenario,):
                row, root, _ = sample(out, mode, step, index, configs[mode])
                rows.append(row)
                write(out / "cold.csv", rows)
                print(mode, step, index, round(row["total"], 3), flush=True)
            shutil.rmtree(root)
    phases, servers = [], {}
    for mode, scenario in runs:
        if scenario in EDITS or mode not in TIME_PASSES_MODES:
            continue
        found, cpu = instrument(out, mode, scenario, configs[mode])
        phases += found
        write(out / "phases.csv", phases, PHASE_FIELDS)
        if cpu:
            print(f"{mode}: processor time of zrust-codegen: {cpu}", flush=True)
    for mode in modes if "sources" in args.scenarios else ():
        _, root, binary = sample(out, mode, "sources", 0, configs[mode], timings=True)
        report = max(root.glob("target/**/cargo-timings/cargo-timing-*.html"), default=None)
        if report is None:
            raise FileNotFoundError(f"missing Cargo timing report for {mode} sources")
        retained = out / "timings" / mode if args.keep_timings else None
        data = timing_data(report, retained)
        details += breakdown(mode, data)
        write(out / "units.csv", details, BREAKDOWN_FIELDS)
        chain = critical_path(data)
        if retained is not None:
            (retained / "critical-edges.json").write_text(json.dumps(critical_edges(chain), indent=2) + "\n")
        print(f"{mode}: critical path", " > ".join(f"{u['name']} {u['duration']:.2f}" for u in chain))
        servers[mode] = root, binary
    definitions = []
    for index in range(1, args.workspace + 1):
        for mode in order(list(servers), index - 1) if servers else ():
            for name, options in WORKSPACES.items():
                definitions.append(dict(mode=mode, settings=name, round=index, **workspace(out, *servers[mode], "-zr0", options)))
                write(out / "workspace.csv", definitions)
                print(definitions[-1], flush=True)
    for root, _ in servers.values():
        shutil.rmtree(root)
    if args.bound:
        write(out / "frontend.csv", bound(out, configs["nightly"], args.bound))
    (out / "summary.json").write_text(json.dumps(summarize(rows), indent=2) + "\n")
    print((out / "summary.json").read_text())


# What the server may put off: its own index, and what it runs Cargo for.
WORKSPACES = {
    "default": {"checkOnSave": False},
    "deferred": {"checkOnSave": False, "cachePriming": {"enable": False}, "procMacro": {"enable": False},
                 "cargo": {"buildScripts": {"enable": False}}},
}

if __name__ == "__main__":
    main()
