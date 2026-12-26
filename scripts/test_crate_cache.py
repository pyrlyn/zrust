#!/usr/bin/env python3
"""Two copies of a tiny crate share ZRUST_CRATE_CACHE; the second rustc is a hit."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = "fn main() { println!(\"cache-hit\"); }\n"
MANIFEST = "[package]\nname = \"probe\"\nversion = \"0.1.0\"\nedition = \"2021\"\n"


def write_crate(path: Path) -> Path:
    src = path / "src"
    src.mkdir(parents=True)
    (path / "Cargo.toml").write_text(MANIFEST)
    (path / "Cargo.lock").write_text("#\n")
    (src / "main.rs").write_text(SOURCE)
    return src / "main.rs"


def rustc(crate: Path, out: Path, cache: Path, verbose: Path, zrust: Path) -> subprocess.CompletedProcess:
    # Cache keys compare UTF-8 path bytes against the real workspace root. On
    # macOS tempfile is under /var/folders, a symlink to /private/var/folders,
    # so unresolved argv and CARGO_MANIFEST_DIR miss the remapped prefix and
    # two copies of the crate get two keys.
    out.mkdir(parents=True, exist_ok=True)
    crate = crate.resolve()
    out = out.resolve()
    cache = cache.resolve()
    verbose = verbose.resolve()
    env = dict(os.environ)
    env.update(
        ZRUST_CRATE_CACHE=str(cache),
        ZRUST_CACHE_VERBOSE=str(verbose),
        CARGO_MANIFEST_DIR=str(crate),
        CARGO_PKG_NAME="probe",
        CARGO_PKG_VERSION="0.1.0",
        CARGO_TARGET_DIR=str(out),
    )
    return subprocess.run(
        [
            str(zrust),
            str(crate / "src" / "main.rs"),
            "--crate-name",
            "probe",
            "--crate-type",
            "bin",
            "--emit=link",
            "-Cextra-filename=-cc",
            f"--out-dir={out}",
        ],
        cwd=crate,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )


def driver() -> Path:
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        return Path(sys.argv[1])
    return ROOT / "zig-out" / "bin" / "zrust-rustc"


class CrateCacheWorktree(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = driver()
        if not path.is_file():
            raise unittest.SkipTest(f"missing {path}; build ZRust first")
        cls.driver = path.resolve()

    def test_second_checkout_restores_the_crate(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            self.check_second_checkout(Path(tmp))

    def test_checkouts_under_a_symbolic_link_share_the_cache(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            real = Path(tmp) / "real"
            link = Path(tmp) / "link"
            real.mkdir()
            try:
                link.symlink_to(real, target_is_directory=True)
            except OSError as err:
                self.skipTest(f"no symbolic links here: {err}")
            self.check_second_checkout(link)

    def check_second_checkout(self, root: Path):
        a = root / "a"
        b = root / "b"
        write_crate(a)
        shutil.copytree(a, b)
        cache = root / "cache"
        verbose = root / "reuse"
        verbose.write_text("")
        first = rustc(a, root / "out-a", cache, verbose, self.driver)
        self.assertEqual(first.returncode, 0, first.stderr[-750:] + first.stdout[-750:])
        self.assertNotIn("crate cache: hit", first.stderr)
        self.assertTrue(any(root.joinpath("out-a").iterdir()), "first rustc wrote no output")
        second = rustc(b, root / "out-b", cache, verbose, self.driver)
        self.assertEqual(second.returncode, 0, second.stderr[-750:] + second.stdout[-750:])
        self.assertIn(
            "crate cache: hit probe",
            second.stderr,
            f"stderr={second.stderr!r} stdout={second.stdout!r} cache={list(cache.rglob('*'))}",
        )
        binary = next(p for p in (root / "out-b").iterdir() if p.is_file() and os.access(p, os.X_OK))
        ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual(ran.stdout, "cache-hit\n")


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
