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

    def test_partial_crate_cannot_be_freed(self):
        result = summary(FALLBACK + detail(1, 1, ATOMIC) + FALLBACK)
        self.assertEqual(result["reasons"][0]["crates_freed_alone"], [])

    def test_windows_path_and_reason_suffix(self):
        self.assertEqual(zjit_coverage.crate_of(r"C:\x.y\deps\foo-1234abcd.foo.zrmir"), "foo")
        result = summary(PREFIX + "LLVM, zjit refused it: zjit\n")
        self.assertEqual((result["zjit"], result["llvm"]), (0, 1))

    def test_unknown_outcomes_block_coverage_gate(self):
        command = [sys.executable, zjit_coverage.__file__, "--min-coverage", "100"]
        for line in ("skipped", ATOMIC, "refused ?/2 in the unit: bad"):
            process = subprocess.run(command, input=NATIVE + PREFIX + line, text=True, capture_output=True)
            self.assertEqual(process.returncode, 1, line)

    def test_object_cache_line_is_no_unit(self):
        command = [sys.executable, zjit_coverage.__file__, "--min-coverage", "100"]
        log = NATIVE + "zrust-codegen: object cache: 3 hits, 1 misses\n"
        process = subprocess.run(command, input=log, text=True, capture_output=True)
        self.assertEqual(process.returncode, 0, process.stderr)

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

    def test_crates_of_units(self):
        self.assertEqual(zjit_coverage.crate_of("/t/debug/deps/memchr-0123abcd4567ef89.memchr.5f1e-cgu.0.rcgu.zrmir"), "memchr")
        self.assertEqual(zjit_coverage.crate_of("hir_ty.hir_ty.501a0a809594ca4c-cgu.07.rcgu.zrmir"), "hir_ty")
        self.assertEqual(zjit_coverage.crate_of("build_script_build-1234abcd.x-cgu.0.rcgu.zrmir"), "build_script_build")
        one, two = "zrust-codegen: /d/a-0123abcd.a.1-cgu.0.rcgu.zrmir: ", "zrust-codegen: /d/b-4567cdef.b.2-cgu.3.rcgu.zrmir: "
        log = (one + "LLVM, zjit refused it: " + ATOMIC + "\n" + one + "refused 1/2 in the unit: " + ATOMIC + "\n"
               + one + "refused 2/2 in the unit: " + CAST + "\n" + two + "LLVM, zjit refused it: " + CAST + "\n"
               + two + "refused 1/1 in the unit: " + CAST + "\n")
        result = summary(log)
        self.assertEqual(result["llvm_crates"], [("a", 1), ("b", 1)])
        by_reason = {r["reason"]: r for r in result["reasons"]}
        cast = by_reason["the cast `float_to_int`"]
        self.assertEqual((cast["crates"], cast["crates_freed_alone"]), (["a", "b"], ["b"]))
        atomic = by_reason["the intrinsic `atomic_*`"]
        self.assertEqual((atomic["crates"], atomic["crates_freed_alone"]), (["a"], []))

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
