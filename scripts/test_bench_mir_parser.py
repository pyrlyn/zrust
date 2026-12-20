"""Check that the parser benchmark formats its help and writes its raw rows only to a new directory it may trust."""
import sys
import unittest
from unittest.mock import patch

import bench_mir_parser
import bench_mir_transitive
from bench_output_cases import OutputCases


class Help(unittest.TestCase):
    def test_help_formats(self):
        # argparse rejects a help string with a bare "%" when it is added (Python 3.14) or printed.
        with patch.object(sys, "argv", ["bench_mir_parser.py", "--help"]), patch("sys.stdout"):
            with self.assertRaises(SystemExit) as raised:
                bench_mir_parser.main()
        self.assertEqual(raised.exception.code, 0)


class Output(OutputCases, unittest.TestCase):
    module = bench_mir_parser
    entry = bench_mir_parser
    flags = ()

    def argv(self, out):
        return [self.entry.__file__, *self.flags, "--source", str(self.root), "--out", str(out)]

    def main(self):
        self.entry.main()

    def refused(self, out):
        # A parser error on a forwarded flag must not count as an output rejection.
        with patch.object(self.module, "create_output", wraps=self.module.create_output) as check, \
                patch.object(self.module.cargo_external, "create", side_effect=AssertionError("prepared workspace")):
            super().refused(out)
        check.assert_called_once_with(str(out))

    def test_empty_output(self):
        self.refused("")


class TransitiveOutput(Output):
    entry = bench_mir_transitive


class SharedOutput(TransitiveOutput):
    flags = ("--shared", "--upstream-parser")


if __name__ == "__main__":
    unittest.main()
