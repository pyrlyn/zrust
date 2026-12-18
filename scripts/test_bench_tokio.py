"""Run benign fake test executables through the Tokio results collector."""
import os
import tempfile
import unittest
from pathlib import Path

import bench_tokio as bench


@unittest.skipUnless(os.name == "posix", "the fixture uses POSIX shell executables")
class TokioResults(unittest.TestCase):
    def test_a_failed_binary_without_a_libtest_result_is_counted(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / bench.TOKIO_PACKAGE).mkdir(parents=True)
            target = root / "target"
            target.mkdir()
            normal_failure = target / "assertion"
            normal_failure.write_text("#!/bin/sh\nprintf '%s\\n' 'test result: FAILED. 2 passed; 1 failed'\nexit 101\n")
            crash = target / "unreported"
            crash.write_text("#!/bin/sh\nprintf '%s\\n' 'early failure' >&2\nexit 7\n")
            clean_custom = target / "custom-success"
            clean_custom.write_text("#!/bin/sh\nexit 0\n")
            for executable in (normal_failure, crash, clean_custom):
                executable.chmod(0o700)
            log = root / "results.log"
            self.assertEqual(bench.run_tests([normal_failure, crash, clean_custom], root, target, log), (2, 2, []))
            self.assertIn("exited 7 without reported test failures", log.read_text())
