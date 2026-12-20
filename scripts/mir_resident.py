"""Drive the serialized MIR session, keeping diagnostics separate from scalar tables."""
from contextlib import contextmanager
import os
import subprocess
import tempfile
import threading
import time

from mir_common import RUNNER, events


@contextmanager
def session(root, env, cache, package, function):
    command = [RUNNER, "--trace", "--resident", "--warm", "--recheck", f"--mir-cache={cache}",
               "--manifest-path=Cargo.toml", f"--package={package}", f"--root={package}::{function}"]
    with tempfile.TemporaryFile() as output, subprocess.Popen(
            command, cwd=root, env=env, stdin=subprocess.PIPE, stdout=output, stderr=subprocess.PIPE) as proc:
        def request(*, reject=None):
            offset = output.tell()
            first = None
            lines = []
            timer = threading.Timer(120, proc.kill)
            timer.start()
            try:
                start = time.perf_counter_ns()
                proc.stdin.write(b"\n")
                proc.stdin.flush()
                for line in proc.stderr:
                    if line.startswith(b"mir first_result "):
                        first = time.perf_counter_ns() - start
                    lines.append(line)
                    if line.startswith(b"mir result "):
                        break
            finally:
                timer.cancel()
            log = b"".join(lines).decode()
            answers = os.pread(output.fileno(), output.tell() - offset, offset)
            trace = dict(events(log))
            if reject:
                reasons = (reject,) if isinstance(reject, str) else reject
                if answers or trace or not any(r in log for r in reasons) or proc.wait(timeout=10) != 2:
                    raise AssertionError(f"expected rejection with {reject}, got {len(answers)} bytes\n{log}")
                return
            if first is None or "result" not in trace or len(answers) != 0x110000 - 0x800:
                raise AssertionError(f"incomplete response ({len(answers)} bytes)\n{log}")
            return first, answers, trace

        try:
            yield request
            if proc.poll() is None:
                proc.stdin.close()
                if proc.wait(timeout=10):
                    raise AssertionError(proc.stderr.read().decode())
        finally:
            if proc.poll() is None:
                proc.kill()


def snapshot(cache):
    return {f.name: f.read_bytes() for f in cache.iterdir() if f.suffix in (".zmc", ".zmw")}
