"""Check the documented commands against the installed driver during the Unix smoke test."""

import re
import subprocess
import tempfile
import unittest
from pathlib import Path


class Documentation(unittest.TestCase):
    def test_local_links(self):
        for page in (Path("README.md"), Path("toolchain.md"), *Path("docs").rglob("*.md")):
            for link in re.findall(r"\]\(([^):\s]+)\)", page.read_text()):
                with self.subTest(page=page, link=link):
                    name, _, anchor = link.partition("#")
                    target = page.parent / name if name else page
                    self.assertTrue(target.exists(), str(target))
                    if anchor:
                        headings = re.findall(r"^#+ (.+)$", target.read_text(), re.MULTILINE)
                        slugs = [re.sub(r"[^\w -]", "", h.lower()).replace(" ", "-") for h in headings]
                        self.assertIn(anchor, slugs)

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
