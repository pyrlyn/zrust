"""The cases a benchmark script's --out must refuse, shared by the tests of each script that writes raw rows."""
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch


class OutputCases:
    """Mixed into a TestCase that sets `module` and `argv(out)`; run `module.main()` must stop before measuring."""

    module = None

    def argv(self, out):
        raise NotImplementedError

    def main(self):
        self.module.main()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.root.chmod(0o700)

    def refused(self, out):
        # The platform check comes first; pretend to be Apple Silicon so the output is what is refused.
        with patch.object(sys, "argv", self.argv(out)), \
                patch("platform.system", return_value="Darwin"), patch("platform.machine", return_value="arm64"), \
                patch.object(self.module.subprocess, "check_output", side_effect=AssertionError("ran past the check")):
            with self.assertRaises(SystemExit) as raised, patch("sys.stderr"):
                self.main()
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
