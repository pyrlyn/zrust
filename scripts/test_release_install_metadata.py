#!/usr/bin/env python3
"""Exercise release consumer metadata with synthetic archives; no external installs."""
import hashlib
from pathlib import Path
import subprocess
import sys
import tempfile
import tomllib
import unittest

SCRIPT = Path(__file__).with_name("release-install-metadata.py")
VERSION = "1.2.3"
MAC = "zrust-v1.2.3-aarch64-apple-darwin.tar.gz"
LINUX = "zrust-v1.2.3-x86_64-unknown-linux-gnu.tar.gz"

class MetadataTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / "out"
        self.hashes = {}
        for name in (MAC, LINUX):
            data = name.encode()
            (self.root / name).write_bytes(data)
            self.hashes[name] = hashlib.sha256(data).hexdigest()
        self.sums = self.root / "SHA256SUMS"
        self.sums.write_text("".join(f"{digest}  {name}\n" for name, digest in self.hashes.items()))

    def run_generator(self, version=VERSION):
        return subprocess.run([sys.executable, str(SCRIPT), version, str(self.root), str(self.out)], capture_output=True)

    def test_correct_exact_platform_mapping(self):
        result = self.run_generator()
        self.assertEqual(result.returncode, 0, result.stderr)
        spec = tomllib.loads((self.out / "zrust.mise.toml").read_text())["tools"]["github:pyrlyn/zrust"]
        self.assertEqual((spec["version"], spec["strip_components"], spec["bin_path"]), (VERSION, 1, "bin"))
        ruby = (self.out / "zrust.rb").read_text()
        # Bundled runtime libraries stay private to the keg instead of being linked into Homebrew's lib/.
        self.assertIn('libexec.install "bin", "lib"', ruby)
        self.assertIn('bin.install_symlink Dir[libexec/"bin/*"]', ruby)
        self.assertNotIn("lib.install", ruby.replace("libexec.install", ""))
        self.assertNotIn("odie", ruby)
        self.assertNotIn("OS.mac?", ruby)
        self.assertIn("  on_macos do\n    on_arm do\n", ruby)
        self.assertIn("  on_linux do\n    on_intel do\n", ruby)
        for platform, name in (("macos-arm64", MAC), ("linux-x64", LINUX)):
            digest = self.hashes[name]
            self.assertEqual(spec["platforms"][platform], {"asset_pattern": name, "checksum": f"sha256:{digest}"})
            self.assertIn(f"/releases/download/v{VERSION}/{name}", ruby)
            self.assertIn(f'sha256 "{digest}"', ruby)

    def test_mutated_asset_rejected_before_writing(self):
        (self.root / MAC).write_bytes(b"changed")
        self.assertNotEqual(self.run_generator().returncode, 0)
        self.assertFalse(self.out.exists())

    def test_duplicate_checksum_rejected(self):
        self.sums.write_text(self.sums.read_text() * 2)
        self.assertNotEqual(self.run_generator().returncode, 0)
        self.assertFalse(self.out.exists())

    def test_noncanonical_version_rejected(self):
        self.assertNotEqual(self.run_generator("01.2.3").returncode, 0)
        self.assertFalse(self.out.exists())

if __name__ == "__main__":
    unittest.main()
