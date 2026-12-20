"""Check that the MIR benchmark writes its raw rows only to a new directory it may trust."""
import unittest

import bench_mir
from bench_output_cases import OutputCases


class Output(OutputCases, unittest.TestCase):
    module = bench_mir

    def argv(self, out):
        return ["bench_mir.py", "--out", str(out)]


if __name__ == "__main__":
    unittest.main()
