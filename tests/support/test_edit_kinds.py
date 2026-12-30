"""Runs edit-kinds.sh against a stand-in for the driver, which builds a program printing what the edited source says."""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("edit-kinds.sh").resolve()
AUDIT = "zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0"
DRIVER = f"""#!{sys.executable}
import os, re, sys
from pathlib import Path
assert sys.argv[1:] == ["cargo", "build", "--offline", "-p", "app"], sys.argv
text = Path("lib/src/lib.rs").read_text()
def value(pattern):
    return int(re.search(pattern, text)[1])
printed = " ".join(map(str, (value(r"body\\(\\) -> u64 \\{{ (\\d+)"), 5 + value(r"into\\(\\) \\+ (\\d+)"), 4 * value(r"x \\* (\\d+) \\}}"),
                             value(r"SCALE: u64 = (\\d+)"), 1 + value(r"\\$x \\+ (\\d+)"), 6)))
program = Path(os.environ["CARGO_TARGET_DIR"], "zrust-0/aarch64-apple-darwin/debug/app")
program.parent.mkdir(parents=True, exist_ok=True)
# The program stays the same file and reads what to print: the first start of every new executable is slow on a
# machine that scans it.
program.with_name("printed").write_text(printed)
if not program.exists():
    program.write_text('#!/bin/sh\\ncat "$(dirname "$0")/printed"\\n')
    program.chmod(0o755)
with open(os.environ["ZRUST_CACHE_VERBOSE"], "a") as live:
    live.write("zrust: edited: reused 2 of 3 units\\n")
if os.environ.get("FAKE_AUDIT"):
    print(os.environ["FAKE_AUDIT"], file=sys.stderr)
"""


def run(work, audit=AUDIT):
    with tempfile.TemporaryDirectory() as tmp:
        driver = Path(tmp, "zrust")
        driver.write_text(DRIVER)
        driver.chmod(0o755)
        Path(tmp, "run").mkdir()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CARGO_", "ZRUST_"))}
        return subprocess.run(["sh", SCRIPT, driver, "dev", work], cwd=Path(tmp, "run"), env=dict(env, FAKE_AUDIT=audit),
                              capture_output=True, text=True, timeout=600)


class EditKinds(unittest.TestCase):
    def test_relative_work_directory(self):
        done = run("rel")
        self.assertEqual((done.returncode, done.stdout.strip()), (0, "edit kinds ok (dev)"), done.stderr)

    def test_a_build_without_an_audit_line_fails(self):
        done = run("rel", audit="")
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("no process summaries", done.stderr)

    def test_a_build_with_llvm_work_fails(self):
        done = run("rel", audit=AUDIT.replace("llvm_compile=0", "llvm_compile=1"))
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("non-native", done.stderr)


if __name__ == "__main__":
    unittest.main()
