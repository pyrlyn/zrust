"""Check that the MIR benchmark writes its raw rows only to a new directory it may trust."""
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import bench_mir


class Output(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.root.chmod(0o700)

    def refused(self, out):
        # The platform check comes first; pretend to be Apple Silicon so the output is what is refused.
        with patch.object(sys, "argv", ["bench_mir.py", "--out", str(out)]), \
                patch("platform.system", return_value="Darwin"), patch("platform.machine", return_value="arm64"), \
                patch.object(bench_mir.subprocess, "check_output", side_effect=AssertionError("ran past the check")):
            with self.assertRaises(SystemExit) as raised, patch("sys.stderr"):
                bench_mir.main()
        self.assertEqual(raised.exception.code, 2)

    def test_traversal(self):
        (self.root / "a").mkdir()
        self.refused(self.root / "a" / ".." / "x")
        self.assertFalse((self.root / "x").exists())

    def test_parent_others_can_write(self):
        shared = self.root / "shared"
        shared.mkdir()
        shared.chmod(0o777)
        self.refused(shared / "results")
        self.assertFalse((shared / "results").exists())

    def test_existing_directory(self):
        (self.root / "old").mkdir()
        self.refused(self.root / "old")

    def test_missing_parent_is_not_created(self):
        self.refused(self.root / "missing" / "results")
        self.assertFalse((self.root / "missing").exists())


if __name__ == "__main__":
    unittest.main()
