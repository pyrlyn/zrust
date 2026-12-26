"""Run benign fake test executables through the Tokio results collector."""
from contextlib import ExitStack, redirect_stdout
import io
import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import bench_tokio as bench
import bench_tokio_incremental as incremental


@unittest.skipUnless(os.name == "posix", "the fixture uses POSIX shell executables")
class TokioResults(unittest.TestCase):
    def test_medians_are_compared_with_the_first_variant_or_nothing(self):
        stock, zrust = ("stock", 10.0, 20.0, 30, 40), ("zrust", 5.0, 6.0, 7, 8)
        self.assertEqual(bench.against([stock, zrust], "stock"), stock[1:])
        base = bench.against([zrust], "stock")
        self.assertEqual([bench.percent(value, of) for value, of in zip(zrust[1:], base)], ["n/a"] * 4)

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


class TokioBenchmarkExit(unittest.TestCase):
    def run_benchmark(self, script, *, build_rc=0, failed=0, timed_out=(), test=False):
        with tempfile.TemporaryDirectory() as tmp, ExitStack() as stack:
            root = Path(tmp)
            out = root / "results"
            argv = [script.__name__, "--tokio", str(root), "--out", str(out), "nightly"]
            if test:
                argv.append("--test")

            def build(*args):
                args[-1].write_text("fixture cargo output\n")
                return (0.0, 0.0, build_rc, 0, "")

            for target, name, kwargs in [
                (script.sys, "argv", {"new": argv}),
                (script.subprocess, "run", {"return_value": SimpleNamespace(returncode=0, stdout="head")}),
                (bench, "toolchain_rustc", {"return_value": "/fake/rustc"}),
                (bench, "build", {"side_effect": build}),
                (bench, "test_binaries", {"return_value": []}),
                (bench, "run_tests", {"return_value": (1, failed, list(timed_out))}),
                (bench, "free_bytes", {"return_value": bench.MIN_FREE_BYTES}),
                (incremental, "edit", {}),
            ]:
                stack.enter_context(patch.object(target, name, **kwargs))
            stack.enter_context(redirect_stdout(io.StringIO()))
            code = script.main()
            self.assertTrue((out / f"{script.__name__}.csv").is_file())
            rows = json.loads((out / f"{script.__name__}.json").read_text())["rows"]
            return code, rows

    def test_clean_benchmark_reports_failure_status_after_writing_results(self):
        for kwargs, column, value in [
            (dict(build_rc=7), "build_rc", 7),
            (dict(test=True, failed=1), "tests_failed", 1),
            (dict(test=True, timed_out=("slow",)), "binaries_timed_out", "slow"),
        ]:
            with self.subTest(column=column):
                code, rows = self.run_benchmark(bench, **kwargs)
                self.assertEqual(rows[0][column], value)
                self.assertEqual(code, 1)
        self.assertEqual(self.run_benchmark(bench, test=True)[0], 0)

    def test_incremental_benchmark_keeps_failed_build_and_exits_nonzero(self):
        code, rows = self.run_benchmark(incremental, build_rc=7)
        self.assertEqual([row["build_rc"] for row in rows], [7])
        self.assertEqual(code, 1)
        self.assertEqual(self.run_benchmark(incremental)[0], 0)
