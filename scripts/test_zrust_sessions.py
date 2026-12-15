"""Failure and recovery cases for the offline T24 experiment."""

import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

if os.name == "posix":
    import fcntl
    from zrust_sessions import transform


@unittest.skipUnless(os.name == "posix", "needs Unix file locks")
class Sessions(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name in (".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock"):
            (self.root / name).touch()
        self.session = self.root / "incremental/probe-abc/s-123-456-789"
        self.session.mkdir(parents=True)
        self.lock = self.session.parent / "s-123-456.lock"
        self.lock.touch()
        self.marker = self.session / "zrust-backend-identity"
        self.marker.write_bytes(b"0123456789abcdef")
        self.raw = self.session / "dep-graph.bin"
        self.data = b"graph" * 200000
        self.raw.write_bytes(self.data)
        self.packed = self.session / "dep-graph.bin.zrust"

    def test_round_trip(self):
        self.raw.chmod(0o640)
        before = self.raw.stat()
        obj = self.session / "keep.o"
        obj.write_bytes(self.data)
        for _ in range(2):
            transform(self.root, "pack")
            self.assertTrue((self.root / "incremental/.zrust-packed").is_dir())
            self.assertFalse(self.raw.exists())
            self.assertLess(self.packed.stat().st_size, before.st_size)
            self.assertEqual(obj.read_bytes(), self.data)
            transform(self.root, "restore")
            self.assertEqual(self.raw.read_bytes(), self.data)
            self.assertEqual(self.raw.stat().st_mode, before.st_mode)
            self.assertEqual(self.raw.stat().st_mtime_ns, before.st_mtime_ns)
            self.assertFalse((self.root / "incremental/.zrust-packed").exists())
            self.assertFalse(self.packed.exists())

    def test_corrupt_or_wrong_session(self):
        transform(self.root, "pack")
        self.marker.write_bytes(b"a" * 16)
        with self.assertRaises(ValueError):
            transform(self.root, "restore")
        self.marker.write_bytes(b"0123456789abcdef")
        self.packed.write_bytes(self.packed.read_bytes()[:-1])
        with self.assertRaises(ValueError):
            transform(self.root, "restore")
        self.assertFalse(self.raw.exists())
        self.assertTrue(self.packed.exists())

    def test_interruption_and_conflict(self):
        original = Path.unlink

        def interrupt(path, *args, **kwargs):
            if path == self.raw:
                raise InterruptedError
            return original(path, *args, **kwargs)

        with patch.object(Path, "unlink", interrupt), self.assertRaises(InterruptedError):
            transform(self.root, "pack")
        self.assertEqual(self.raw.read_bytes(), self.data)
        self.assertTrue(self.packed.exists())
        self.raw.write_bytes(b"new graph")
        with self.assertRaises(ValueError):
            transform(self.root, "restore")
        self.assertEqual(self.raw.read_bytes(), b"new graph")
        self.raw.write_bytes(self.data)
        transform(self.root, "restore")
        self.assertFalse(self.packed.exists())

    def test_locks_and_foreign_files(self):
        for path in (self.root / ".cargo-build-lock", self.lock):
            with path.open("r+") as held:
                fcntl.flock(held, fcntl.LOCK_EX)
                with self.assertRaises(BlockingIOError):
                    transform(self.root, "pack")
        self.marker.unlink()
        transform(self.root, "pack")
        self.assertTrue(self.raw.exists())
        self.assertFalse((self.root / "incremental/.zrust-packed").exists())
        self.marker.write_bytes(b"a" * 16)
        self.raw.rename(self.root / "outside")
        self.raw.symlink_to(self.root / "outside")
        with self.assertRaises(ValueError):
            transform(self.root, "pack")
        self.assertEqual((self.root / "outside").read_bytes(), self.data)
