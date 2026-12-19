"""Check the parser benchmark's command line."""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import bench_mir_parser


class Help(unittest.TestCase):
    def test_help_formats(self):
        # argparse rejects a help string with a bare "%" when it is added (Python 3.14) or printed.
        with patch.object(sys, "argv", ["bench_mir_parser.py", "--help"]), patch("sys.stdout"):
            with self.assertRaises(SystemExit) as raised:
                bench_mir_parser.main()
        self.assertEqual(raised.exception.code, 0)


if __name__ == "__main__":
    unittest.main()
