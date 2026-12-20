"""Check that the native-call benchmark, which shares the parser benchmark's driver, refuses an output it may not trust."""
import unittest

import bench_mir_native
import bench_mir_parser
from bench_output_cases import OutputCases


class Output(OutputCases, unittest.TestCase):
    # The driver, and with it the subprocess calls to stop, lives in bench_mir_parser.
    module = bench_mir_parser

    def argv(self, out):
        return ["bench_mir_native.py", "--source", str(self.root), "--out", str(out)]

    def main(self):
        bench_mir_native.main()


if __name__ == "__main__":
    unittest.main()
