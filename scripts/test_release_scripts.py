"""Check the release version bump and the packaging script's arguments without building or packaging anything."""
import importlib.util
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

HERE = Path(__file__).parent


def load(name):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), HERE / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


version = load("release-version")
packaging = load("package-release")


class NextVersion(unittest.TestCase):
    def test_first_release(self):
        self.assertEqual(version.next_version([], "patch"), ("0.0.1", ""))
        self.assertEqual(version.next_version(["nightly", "v1.2"], "minor"), ("0.1.0", ""))

    def test_bump_resets_lower_fields(self):
        tags = ["v1.2.3"]
        self.assertEqual(version.next_version(tags, "patch"), ("1.2.4", "v1.2.3"))
        self.assertEqual(version.next_version(tags, "minor"), ("1.3.0", "v1.2.3"))
        self.assertEqual(version.next_version(tags, "major"), ("2.0.0", "v1.2.3"))

    def test_compares_numbers_not_text(self):
        self.assertEqual(version.next_version(["v1.9.0", "v1.10.0", "v1.2.0"], "patch"), ("1.10.1", "v1.10.0"))

    def test_ignores_prereleases_and_noncanonical_tags(self):
        tags = ["v1.0.0", "v2.0.0-rc.1", "v01.5.0", "1.4.0", "v1.4", "v1.3.0.1"]
        self.assertEqual(version.next_version(tags, "minor"), ("1.1.0", "v1.0.0"))

    def test_unknown_bump(self):
        with self.assertRaises(ValueError):
            version.next_version(["v1.0.0"], "build")


class PackageArguments(unittest.TestCase):
    def refused(self, *argv):
        with patch.object(packaging, "package", side_effect=AssertionError("packaged")), self.assertRaises(SystemExit):
            packaging.main(["package-release.py", *argv])

    def test_wrong_count(self):
        self.refused("1.2.3", "aarch64-apple-darwin", "zig-out")

    def test_version(self):
        self.refused("v1.2.3", "aarch64-apple-darwin", "zig-out", "dist")
        self.refused("1.2.3-rc.1", "aarch64-apple-darwin", "zig-out", "dist")

    def test_directories_stay_in_the_checkout(self):
        for built, out in (("/tmp/zig-out", "dist"), ("zig-out", "../dist"), ("zig-out", "dist/../../x"), ("", "dist"), (".", "dist")):
            with self.subTest(built=built, out=out):
                self.refused("1.2.3", "aarch64-apple-darwin", built, out)

    def test_accepted(self):
        with patch.object(packaging, "package") as package:
            packaging.main(["package-release.py", "1.2.3", "aarch64-apple-darwin", "zig-out", "dist"])
        root = Path.cwd().resolve()
        package.assert_called_once_with("1.2.3", "aarch64-apple-darwin", root / "zig-out", root / "dist")


class PackageInputs(unittest.TestCase):
    def test_refused_before_any_work(self):
        for version, triple in (("1.2.3/../x", "aarch64-apple-darwin"), ("1.2.3", "../aarch64-apple-darwin"),
                                ("1.2.3", "x86_64-apple-darwin")):
            with self.subTest(version=version, triple=triple), \
                    patch.object(packaging, "command", side_effect=AssertionError("ran llvm-config")):
                with self.assertRaises(ValueError):
                    packaging.package(version, triple, Path("zig-out"), Path("dist"))

class Notices(unittest.TestCase):
    MAC = ["libLLVM.22.1.dylib", "libc++.1.dylib", "libiconv.2.dylib", "libicudata.78.dylib", "libicuuc.78.dylib",
           "libxml2.16.dylib", "libz.1.dylib", "libzrust_codegen_llvm.dylib", "libzrust_shim.dylib", "libzstd.1.dylib"]

    def test_every_bundled_library_has_its_own_notice(self):
        self.assertEqual(packaging.notices_for(self.MAC), [
            "ICU.txt", "LLVM.txt", "libiconv-LGPL-2.1.txt", "libiconv-SOURCE.txt", "libxml2.txt", "zlib.txt",
            "zstd.txt"])
        self.assertEqual(packaging.notices_for(["libz.so.1", "libzstd.so.1", "libLLVM-22.so"]),
                         ["LLVM.txt", "zlib.txt", "zstd.txt"])

    def test_one_notice_does_not_cover_another_library(self):
        # Before, any one non-empty notice let the whole archive through.
        for unknown in ("libstdc++.so.6", "liblzma.5.dylib", "libzz.dylib"):
            with self.subTest(unknown=unknown), self.assertRaises(ValueError):
                packaging.notices_for([*self.MAC, unknown])

    def test_lgpl_library_names_its_source(self):
        text = (packaging.LICENSES / "libiconv-SOURCE.txt").read_text()
        self.assertIn("libiconv 1.18", text)
        self.assertIn("https://ftp.gnu.org/gnu/libiconv/libiconv-1.18.tar.gz", text)
        self.assertIn("Version 2.1, February 1999", (packaging.LICENSES / "libiconv-LGPL-2.1.txt").read_text())

    def test_collect_copies_exactly_the_needed_texts(self):
        with tempfile.TemporaryDirectory() as temp:
            notices = Path(temp) / "THIRD_PARTY_LICENSES"
            packaging.collect_notices(["libz.1.dylib", "libzrust_shim.dylib"], notices)
            self.assertEqual(sorted(p.name for p in notices.iterdir()), ["zlib.txt"])
            self.assertEqual((notices / "zlib.txt").read_bytes(), (packaging.LICENSES / "zlib.txt").read_bytes())

if __name__ == "__main__":
    unittest.main()
