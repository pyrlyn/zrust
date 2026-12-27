"""Time source save through an LSP document symbol on Apple Silicon."""
import argparse
import csv
import json
import os
import select
from pathlib import Path
import shutil
import subprocess
import time

import backend_audit
import cargo_external
from bench_tokio import NIGHTLY_TOOLCHAIN, toolchain_rustc
from bench_tokio_incremental import counts

TARGET = "aarch64-apple-darwin"
MODES = ("nightly", "current", "jit")
# Modes whose rows must carry a live ZRust backend audit. Stock rustc and Forge do not.
ZRUST_MODES = ("current", "jit")
CONFIG = cargo_external.RUST_ANALYZER
# Cargo may replay stderr even for fresh dependencies. Save only live rustc
# compilations and forward diagnostics to Cargo in the original format.
WRAPPER = """#!/bin/bash
suffix=
for arg in "$@"; do
    case "$arg" in
        --emit=dep-info,metadata) suffix=probe ;;
        --emit=*) suffix=log ;;
    esac
done
if [ -z "$suffix" ]; then exec "$@"; fi
log=$LIVE/$$.$suffix
export ZRUST_CACHE_VERBOSE=$LIVE/$$.reuse
# A fixed descriptor could replace one of Cargo's jobserver pipes.
exec "$@" 2> >(tee "$log" >&2)
"""


def probe(binary, workspace, marker, symbol, log):
    env = dict(os.environ, PROBE_SERVER=str(binary), PROBE_SYMBOL=symbol, PROBE_VERSION="0.0.0" + marker,
               PROBE_LOG=str(log), PROBE_ROOT=workspace.as_uri())
    script = Path(__file__).resolve().with_name("lsp_editor.vim")
    # Vim writes the result immediately after checking it. Include the editor
    # startup in total time, but wait for a clean shutdown outside the timer.
    with subprocess.Popen(["vim", "-Nu", "NONE", "-i", "NONE", "-n", "-es", "-S", script],
                          cwd=workspace, env=env, stdout=subprocess.PIPE) as editor:
        try:
            if not select.select([editor.stdout], [], [], 90)[0]:
                raise TimeoutError("no result from Vim")
            line = editor.stdout.readline()
            # Vim prints nothing when it rejects the version, the symbol or its kind.
            if not line:
                raise RuntimeError(f"Vim rejected the LSP response or failed, see its stderr and {log}")
            row = json.loads(line)
            if row["symbol"] != symbol or row["version"].split()[0] != env["PROBE_VERSION"]:
                raise RuntimeError(f"wrong LSP response: {row}")
            end = time.perf_counter()
            if editor.wait(timeout=15):
                raise RuntimeError(f"Vim failed, see {log}")
            return row["init"], row["request"], end, row["version"]
        finally:
            if editor.poll() is None:
                editor.kill()


def prepare(out, checkout, prefix, base):
    cargo_external.create(out / "snapshot", checkout)
    for mode in MODES:
        shutil.copytree(out / "snapshot", out / mode)
    (out / "wrapper").write_text(WRAPPER)
    (out / "wrapper").chmod(0o700)
    editor = out / "editor"
    editor.mkdir()
    (editor / "Cargo.toml").write_text(
        '[package]\nname="probe"\nversion="0.1.0"\nedition="2024"\n[lib]\npath="probe.rs"\n')
    (editor / "probe.rs").write_text("fn old_on_disk() {}\n")
    # Keep the LLVM provider out of reach without moving any installed file.
    install(out / "base", base)
    install(out / "native", prefix)


def install(native, prefix):
    for name in ("bin/zrust", "bin/zrust-rustc", "bin/zrust-codegen", "bin/zrust-jit", "bin/zrust-jit-ld",
                 "lib/libzrust_shim.dylib"):
        (native / name).parent.mkdir(exist_ok=True, parents=True)
        shutil.copy2(prefix / name, native / name)


def config(out, mode, native=None, package=CONFIG["package"], binary=CONFIG["binary"], jobs=16):
    """The build command of `mode`, its environment and its program. `native` runs the mode through `zrust cargo`."""
    native = mode == "jit" if native is None else native
    rc = Path(toolchain_rustc(NIGHTLY_TOOLCHAIN))
    cmd = [rc.with_name("cargo"), "build", "--offline", "--locked", f"-j{jobs}",
           "-p", package, "--bin", binary]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST"))}
    env.update(RUSTC=str(rc), RUSTC_WRAPPER=str(out / "wrapper"), CARGO_INCREMENTAL="1",
               PATH=str(rc.parent) + os.pathsep + env["PATH"], CARGO_HOME=os.environ.get("CARGO_HOME", str(Path.home() / ".cargo")),
               RUSTUP_TOOLCHAIN=NIGHTLY_TOOLCHAIN)
    target = out / mode / "target"
    env["CARGO_TARGET_DIR"] = str(target)
    env["CARGO_BUILD_BUILD_DIR"] = str(target)
    if mode != "nightly":
        tools = out / ("native/bin" if mode == "jit" else "base/bin")
        env.update(RUSTC=str(tools / "zrust-rustc"), ZRUST_RUSTC=str(rc),
                   ZRUST_INCREMENTAL="always", ZRUST_BACKEND="zjit-debug", ZRUST_BACKEND_AUDIT="1")
    if native:
        cmd = [tools / "zrust", "cargo", *cmd[1:]]
        target = target / "zrust-*" / TARGET
    return cmd, env, target / "debug" / binary


def edit(root, snapshot, step, index):
    path, old, new = CONFIG["body"]
    body = (snapshot / path).read_text()
    api = (snapshot / CONFIG["api"]).read_text()
    if body.count(old) != 1:
        raise ValueError("version formatter changed")
    if step == "body":
        marker = f"-zr{index}"
        (root / path).write_text(body.replace(old, new.format(marker=marker)))
        return marker
    if step == "api":
        (root / CONFIG["api"]).write_text(api + '\npub fn zrust_api() -> u32 { 73 }\n')
        expr = 'write!(f, "{}-api{}-{}", self.version, ide_ssr::zrust_api(), cfg!(feature = "force-always-assert"))?;'
        (root / path).write_text(body.replace(old, expr))
        return "-api73-false"
    if step == "feature":
        return "-api73-true"
    if step == "hir-ty-api":
        library = "crates/hir-ty/src/lib.rs"
        (root / library).write_text((snapshot / library).read_text() + f"\npub const ZRUST_API: usize = {index};\n")
    if step in ("private", "line"):
        path, *change = CONFIG["private"]
        text = (snapshot / path).read_text()
        for old, new in (change, CONFIG["private_line"])[:2 if step == "line" else 1]:
            if text.count(old) != 1:
                raise ValueError(f"{path} no longer has the edited line")
            text = text.replace(old, new)
        (root / path).write_text(text)
    if step == "revert":
        (root / CONFIG["api"]).write_text(api)
        (root / path).write_text(body)
    return ""


def sample(out, mode, step, index, config):
    cmd, env, binary = config
    if step == "feature":
        cmd = [*cmd, "--features", "force-always-assert"]
    name = f"{mode}-{step}-{index}"
    live = out / name
    live.mkdir()
    env = dict(env, LIVE=str(live))
    root = out / mode
    with (live / "cargo").open("wb") as log:
        start = time.perf_counter()
        marker = edit(root, out / "snapshot", step, index)
        subprocess.run(cmd, cwd=root, env=env, stdout=log, stderr=log, check=True)
        built = time.perf_counter()
        # A native build's directory is named by a key of its tools.
        if "zrust-*" in binary.parts:
            binary, = root.glob(str(binary.relative_to(root)))
            with binary.open("rb") as launcher:
                if not launcher.read(64).startswith(b"#!/bin/sh\n# Written by zrust-jit-ld"):
                    raise RuntimeError("missing native launcher")
        symbol = "probe_" + name.replace("-", "_")
        init, request, end, version = probe(binary, out / "editor", marker, symbol, live / "editor")
    return dict(mode=mode, step=step, index=index, build=built-start, init=init, request=request,
                total=end-start, version=version, symbol=symbol, **account(live, mode, step))


def account(live, mode, step):
    logs = list(live.glob("*.log"))
    probes = list(live.glob("*.probe"))
    rejected = sum("cannot determine Cargo profile" in p.read_text(errors="replace") for p in probes)
    if any(backend_audit.PREFIX in p.read_text(errors="replace") for p in probes):
        raise RuntimeError("unexpected code generation in metadata-only probe")
    if mode == "jit" and rejected:
        raise RuntimeError("driver rejected a build script probe")
    audit = []
    units = reused = 0
    if step == "noop" and logs:
        raise RuntimeError("unexpected compilation without a source change")
    if mode in ZRUST_MODES:
        for path in logs:
            regular, hits, _, _ = counts(path.with_suffix(".reuse"))
            entries = backend_audit.read(path.read_text(errors="replace").splitlines())
            # A fully reused crate may still have a fresh allocator shim.
            fully_reused = not entries and regular > 0 and hits == regular
            valid = (len(entries) == 1 and backend_audit.native_invocation(entries[0])
                     and entries[0]["units"] in (regular - hits, regular - hits + 1))
            if not (fully_reused or valid):
                raise RuntimeError(f"incomplete or non-native audit in {path}")
            units += regular
            reused += hits
            audit.extend(entries)
        if step != "noop" and not audit:
            raise RuntimeError(f"missing audit in {live}")
    return dict(probes=len(probes), rejected=rejected, rustc=len(logs), regular=units, reused=reused,
                **backend_audit.summarize(audit)["totals"])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--checkout", type=Path, required=True)
    parser.add_argument("--base", type=Path, required=True)
    parser.add_argument("--prefix", type=Path, default=Path("zig-out"))
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--native-base", action="store_true",
                        help="build the base like the candidate, through `zrust cargo` and the native runner")
    args = parser.parse_args()
    out = args.out.resolve()
    out.mkdir()
    prepare(out, args.checkout, args.prefix, args.base)
    # A native base differs from the candidate only in its installed tools, the runner among them.
    configs = {m: config(out, m, m == "jit" or (m == "current" and args.native_base)) for m in MODES}
    steps = [("cold", 0), ("noop", 0)] + [("body", i) for i in range(1, args.rounds + 1)]
    steps += [("api", 0), ("feature", 0), ("revert", 0)]
    with (out / "rows.csv").open("w") as stream:
        writer = None
        for step, i in steps:
            offset = i % len(MODES)
            for mode in MODES[offset:] + MODES[:offset]:
                row = sample(out, mode, step, i, configs[mode])
                if writer is None:
                    writer = csv.DictWriter(stream, fieldnames=row.keys(), lineterminator="\n")
                    writer.writeheader()
                writer.writerow(row)
                stream.flush()
                print(mode, step, i, round(row["total"], 3), flush=True)


if __name__ == "__main__":
    main()
