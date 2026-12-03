"""Check the documented commands against the installed driver during the Unix smoke test."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path


class Documentation(unittest.TestCase):
    def test_hello_output(self):
        driver = Path("zig-out/bin/zrust").resolve()
        source = Path("tests/run-pass/hello.rs").resolve()
        with tempfile.TemporaryDirectory() as work:
            subprocess.run([driver, "build", source], cwd=work, check=True)
            executable = Path(work, "target/hello")
            self.assertEqual(subprocess.check_output([executable], text=True), "hello\n")
            for page in (Path("README.md"), Path("docs/AGENT_PROMPT.md")):
                with self.subTest(page=page):
                    example = re.search(r"build tests/run-pass/hello\.rs(?: -C panic=abort)? && (\./[^`\s]+)", page.read_text())
                    self.assertIsNotNone(example)
                    self.assertEqual(Path(work, example[1]), executable)


if __name__ == "__main__":
    unittest.main()
