"""Check the quiet-machine monitor's command line."""
import subprocess
import sys
import unittest
from pathlib import Path

SCRIPT = Path(__file__).with_name("bench_quiet.py")


class Usage(unittest.TestCase):
    def run_monitor(self, *args):
        return subprocess.run([sys.executable, "-B", str(SCRIPT), *args], capture_output=True, text=True,
                              cwd=SCRIPT.parents[1], timeout=30)

    def test_only_existing_benchmarks_are_offered(self):
        # Every benchmark the usage line names must be importable, or the monitor crashes after waiting for quiet.
        for name in ("bench_body", "nonexistent"):
            run = self.run_monitor(name)
            self.assertEqual(run.returncode, 1, run.stderr)
            self.assertIn("usage: bench_quiet.py bench_answer", run.stderr)
            self.assertNotIn("Traceback", run.stderr)
        self.assertTrue(SCRIPT.with_name("bench_answer.py").is_file())


if __name__ == "__main__":
    unittest.main()
