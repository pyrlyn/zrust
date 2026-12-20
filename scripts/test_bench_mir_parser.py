"""Check that the parser benchmark formats its help and writes its raw rows only to a new directory it may trust."""
import sys
import unittest
from unittest.mock import patch

import bench_mir_parser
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

    def argv(self, out):
        return ["bench_mir_parser.py", "--source", str(self.root), "--out", str(out)]


if __name__ == "__main__":
    unittest.main()
