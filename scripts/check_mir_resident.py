"""Change workspace membership while the resident parser recheck is in flight."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import resource
import signal
import subprocess
import tempfile
import time

import bench_mir_parser as parser
import cargo_external
import mir_resident


def pending_dep_info(pid):
    command = subprocess.check_output(["/bin/ps", "-ww", "-p", str(pid), "-o", "command="], text=True)
    binary = mir_resident.RUNNER.with_name("zrust-mir-rustc")
    match = re.search(r" -Cincremental=(/private/tmp/zrust-recheck-[a-f0-9]{32})/incremental$", command)
    if not match or not command.startswith(str(binary) + " "):
        raise AssertionError("expected this runner's private compiler")
    info, = Path(match[1]).glob("*.d")
    return info


def interrupt_undo(request, pid, directory):
    info = pending_dep_info(pid)
    with ThreadPoolExecutor(1) as pool:
        os.kill(pid, signal.SIGSTOP)
        try:
            result = pool.submit(request, reject="ChangedInputs")
            # The parent unlinks stale dep-info immediately before requesting
            # analysis. Keep the child paused through the overlapping walk.
            end = time.monotonic() + 5
            while info.exists() and time.monotonic() < end:
                time.sleep(0.005)
            if info.exists():
                raise AssertionError("the undo never reached the compiler")
            time.sleep(0.75)
            if result.done():
                raise AssertionError("the runner accepted an incomplete recheck")
            transient = directory / "temporary_module.rs"
            transient.touch(exist_ok=False)
            transient.unlink()
        finally:
            os.kill(pid, signal.SIGCONT)
        result.result()


def check(base, source):
    root, cache = base / "ra", base / "mir"
    cargo_external.create(root, source)
    file = root / "crates/parser/src/frontmatter.rs"
    original = file.read_text()
    arm = r"| '\u{0085}'"
    env = dict(parser.cargo_env(), CARGO_TARGET_DIR=str(base / "target"))
    with mir_resident.session(root, env, cache, "parser", "is_rust_whitespace") as request:
        _, baseline, _ = request()
        changed = original.replace(arm, r"| '\u{00A0}' " + arm)
        file.write_text(changed)
        _, table, trace = request()
        if not trace["resident"]["graph_confirmed"]:
            raise AssertionError("this test requires enough descriptors to watch the parser workspace")
        if not table[parser.NBSP] or baseline[parser.NBSP]:
            raise AssertionError("the edit was not observed")
        before = mir_resident.snapshot(cache)
        file.write_text(original)
        interrupt_undo(request, trace["resident"]["pid"], file.parent)
        if before != mir_resident.snapshot(cache):
            raise AssertionError("a rejected undo changed the cache")
        print("Transient module rejected during undo with no execution or cache change")

    # Only this short-lived test process and its next runner inherit the cap.
    # The runner can raise its soft limit during startup, so bound both.
    resource.setrlimit(resource.RLIMIT_NOFILE, (256, 256))
    file.write_text(changed)
    with mir_resident.session(root, env, cache, "parser", "is_rust_whitespace") as request:
        request()
        file.write_text(original)
        _, restored, trace = request()
        if restored != baseline or trace["resident"]["graph_confirmed"] or trace["frontend_done"]["cargo_runs"]:
            raise AssertionError("expected a complete recheck without vnode confirmation or Cargo")
        before = mir_resident.snapshot(cache)
        file.write_text(changed)
        with (root / "Cargo.toml").open("a") as manifest:
            manifest.write("# changed\n")
        request(reject="ChangedProject")
        if before != mir_resident.snapshot(cache):
            raise AssertionError("a changed manifest was published")
        print("Full verification passed under the descriptor cap and rejected a changed manifest")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--source", type=Path, required=True)
    args = cli.parse_args()
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp).resolve(), args.source)
