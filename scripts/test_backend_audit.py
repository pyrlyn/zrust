"""Small fixtures for the native provider audit; no Rust or full compiler build required."""

import json
from pathlib import Path
import subprocess
import sys
import unittest

import backend_audit


def line(**changes):
    entry = dict.fromkeys(backend_audit.FIELDS, 0)
    entry.update(success=1, units=2, native=2)
    entry.update(changes)
    return backend_audit.PREFIX + " " + " ".join(f"{key}={value}" for key, value in entry.items()) + "\n"


class BackendAuditTests(unittest.TestCase):
    def parse(self, text):
        return backend_audit.read(text.splitlines())

    def test_repeated_native_observations(self):
        entries = self.parse("Cargo output\n" + line() + line())
        result = backend_audit.summarize(entries)
        self.assertEqual(result["invocations"], 2)
        self.assertEqual(result["native_invocations"], 2)
        self.assertEqual(result["totals"]["units"], 4)

    def test_all_llvm_services_disqualify_native(self):
        for field in backend_audit.FIELDS[4:]:
            with self.subTest(field=field):
                self.assertFalse(backend_audit.native_invocation(self.parse(line(**{field: 1}))[0]))

    def test_unaccounted_cached_failed_or_non_codegen_work(self):
        for changes in (dict(units=0, native=0), dict(native=1), dict(cache=1), dict(success=0)):
            with self.subTest(changes=changes):
                self.assertFalse(backend_audit.native_invocation(self.parse(line(**changes))[0]))

    def test_malformed_audit_lines_are_errors(self):
        for invalid in (backend_audit.PREFIX + " success=1 units=2", line(success=2)):
            with self.subTest(invalid=invalid):
                with self.assertRaises(ValueError):
                    self.parse(invalid)

    def test_cli_checks_independent_counts(self):
        args = [sys.executable, str(Path(backend_audit.__file__)), "--require-native", "--expected-processes", "2", "--expected-units", "4"]
        for text, expected in ((line() + line(), 0), (line(), 1), (line() + line(units=1, native=1), 1),
                               (line() + line(llvm_compile=1), 1), ("", 1)):
            with self.subTest(text=text):
                process = subprocess.run(args, input=text, text=True, capture_output=True)
                self.assertEqual(process.returncode, expected, process.stderr)
                json.loads(process.stdout)


if __name__ == "__main__":
    unittest.main()
