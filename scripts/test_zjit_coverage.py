#!/usr/bin/env python3
"""Refusal-inventory fixtures: repeated observations and incomplete level-2 logs."""

import json
from pathlib import Path
import subprocess
import sys
import unittest

import zjit_coverage


PREFIX = "zrust-codegen: unit: "
NATIVE = PREFIX + "zjit\n"
FALLBACK = PREFIX + "LLVM, zjit refused it: the intrinsic `atomic_load` is not supported by zjit\n"
ATOMIC = "the intrinsic `atomic_load` is not supported by zjit"
CAST = "the cast `float_to_int` is not supported by zjit"


def detail(number, total, reason):
    return PREFIX + f"refused {number}/{total} in the unit: {reason}\n"


def summary(log, fixed=()):
    return zjit_coverage.summarize(zjit_coverage.read(log.splitlines(), True), 25, list(fixed))


class CoverageFixtures(unittest.TestCase):
    def test_repeated_cgu_names_are_distinct_observations(self):
        result = summary(NATIVE + NATIVE + FALLBACK + detail(1, 1, ATOMIC) + FALLBACK + detail(1, 1, CAST))
        self.assertEqual((result["units"], result["zjit"], result["llvm"]), (4, 2, 2))
        self.assertEqual(result["coverage"], 50)
        self.assertEqual(result["reported_units"], 2)
        self.assertEqual([r["freed_alone"] for r in result["reasons"]], [1, 1])

    def test_truncated_sequence_does_not_project_fix(self):
        result = summary(FALLBACK + detail(1, 2, ATOMIC) + FALLBACK + detail(1, 1, CAST), ["atomic_"])
        self.assertEqual(result["incomplete_refusal_units"], 1)
        self.assertEqual(result["reported_units"], 1)
        self.assertEqual(result["freed_by_fixed"], 0)
        self.assertEqual(len(result["reasons"]), 1)

    def test_duplicate_and_inconsistent_numbering(self):
        for malformed in (detail(1, 2, ATOMIC) + detail(1, 2, CAST),
                          detail(1, 2, ATOMIC) + detail(2, 3, CAST), detail(1, 0, ATOMIC)):
            with self.subTest(malformed=malformed):
                result = summary(FALLBACK + malformed)
                self.assertEqual(result["incomplete_refusal_units"], 1)
                self.assertNotIn("refusals", result)

    def test_orphan_detail_and_level_one_are_not_complete(self):
        result = summary(detail(1, 1, ATOMIC) + FALLBACK + NATIVE)
        self.assertEqual(result["orphan_details"], 1)
        self.assertEqual(result["incomplete_refusal_units"], 1)
        self.assertEqual(result["coverage"], 50)

    def test_native_observation_does_not_inherit_earlier_fallback(self):
        result = summary(FALLBACK + detail(1, 1, ATOMIC) + NATIVE + detail(1, 1, CAST))
        self.assertEqual(result["orphan_details"], 1)
        self.assertEqual(result["incomplete_refusal_units"], 0)
        self.assertEqual(result["reported_units"], 1)

    def test_cli_gate_accepts_complete_and_rejects_incomplete(self):
        command = [sys.executable, str(Path(zjit_coverage.__file__)), "--json", "--require-full-refusals"]
        for log, expected in ((NATIVE, 0), (FALLBACK + detail(1, 1, ATOMIC), 0),
                              (FALLBACK + detail(1, 2, ATOMIC), 1), (FALLBACK, 1),
                              (NATIVE + detail(1, 1, ATOMIC), 1), ("", 1)):
            with self.subTest(log=log):
                process = subprocess.run(command, input=log, text=True, capture_output=True)
                self.assertEqual(process.returncode, expected, process.stderr)
                json.loads(process.stdout)


if __name__ == "__main__":
    unittest.main()
