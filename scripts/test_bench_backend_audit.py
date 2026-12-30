"""Fixture-assessment tests for the baseline harness."""

import dataclasses
import unittest

import backend_audit
import bench_backend_audit as harness


def result(rc=0, stderr_extra="", **fields):
    row = dict.fromkeys(backend_audit.FIELDS, 0)
    row.update(success=int(rc == 0), units=2, native=2 if rc == 0 else 0)
    row.update(fields)
    summary = backend_audit.PREFIX + " " + " ".join(f"{key}={value}" for key, value in row.items())
    return {"rc": rc, "seconds": 0.1, "stderr": (stderr_extra + summary + "\n").encode()}


def case_named(name):
    return next(case for case in harness.CASES if case.name == name)


class BaselineAssessment(unittest.TestCase):
    def test_native_requires_output_parity_and_no_helper_provider(self):
        case = case_named("hello-native")
        self.assertTrue(harness.assessment(case, result(), True)["passed"])
        self.assertFalse(harness.assessment(case, result(), False)["passed"])
        self.assertFalse(harness.assessment(case, result(llvm_helpers=1), True)["passed"])

    def test_optimized_uses_llvm_and_strict_refuses(self):
        self.assertTrue(harness.assessment(case_named("hello-optimized"), result(native=0, llvm_compile=2), True)["passed"])
        msg = "zrust-codegen: zjit writes only unoptimized object files\n"
        self.assertTrue(harness.assessment(case_named("hello-optimized-strict"), result(1, msg), None)["passed"])
        self.assertFalse(harness.assessment(case_named("hello-optimized-strict"), result(1, msg, llvm_compile=1), None)["passed"])

    def test_mixed_requires_complete_refusal_sequence(self):
        log = ("zrust-codegen: unit: LLVM, zjit refused it: cast is not supported by zjit\n"
               "zrust-codegen: unit: refused 1/1 in the unit: cast is not supported by zjit\n")
        case = case_named("variadic-call-mixed")
        self.assertTrue(harness.assessment(case, result(stderr_extra=log, native=1, llvm_compile=1), True)["passed"])
        self.assertFalse(harness.assessment(case, result(stderr_extra=log.replace("1/1", "1/2"), native=1, llvm_compile=1), True)["passed"])

    def test_timeout_is_not_a_valid_strict_refusal(self):
        candidate = result(1, "zjit writes only unoptimized object files")
        candidate["timed_out"] = True
        self.assertFalse(harness.assessment(case_named("hello-optimized-strict"), candidate, None)["passed"])

    def test_helper_case_not_confused_with_native_only(self):
        helpers = dataclasses.replace(case_named("atomics-with-helpers"), expectation="helpers")
        self.assertTrue(harness.assessment(helpers, result(llvm_helpers=1), True)["passed"])
        self.assertFalse(harness.assessment(helpers, result(), True)["passed"])
        self.assertFalse(harness.assessment(case_named("hello-native"), result(llvm_helpers=1), True)["passed"])

    def test_missing_summary_and_wrong_unit_accounting_fail(self):
        self.assertFalse(harness.assessment(case_named("hello-native"), {"rc": 0, "seconds": 0.0, "stderr": b""}, True)["passed"])
        self.assertFalse(harness.assessment(case_named("hello-optimized"), result(native=0, llvm_compile=1), True)["passed"])


if __name__ == "__main__":
    unittest.main()
