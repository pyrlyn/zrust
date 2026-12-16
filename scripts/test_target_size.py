import collections
import contextlib
import io
import os
from pathlib import Path
import tempfile
import unittest

import target_size


class StorageEstimateTest(unittest.TestCase):
    def test_kinds_count_logical_and_allocated_bytes_once(self):
        with tempfile.TemporaryDirectory() as root:
            session = Path(root) / "incremental" / "session"
            session.mkdir(parents=True)
            graph = session / "dep-graph.bin"
            graph.write_bytes(b"graph")
            (session / "second.bin").hardlink_to(graph)
            (session / "link").symlink_to(graph)
            self.assertEqual(len(list(target_size.files(root))), 1)
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                target_size.print_kinds(root)
            total = out.getvalue().splitlines()[1].split()
            self.assertEqual(total, ["5", str(graph.stat().st_blocks * 512), "1", "total"])

    def test_missing_target_is_not_zero_bytes(self):
        with tempfile.TemporaryDirectory() as root:
            with self.assertRaises(FileNotFoundError):
                target_size.storage_estimate(Path(root) / "missing")
            with self.assertRaises(FileNotFoundError):
                target_size.print_kinds(Path(root) / "missing")

    def test_hardlinks_duplicates_chunks_and_symlinks(self):
        chunk = b"a" * target_size.COMPRESSION_CHUNK
        other = b"b" * target_size.COMPRESSION_CHUNK
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "a.o").write_bytes(chunk + other)
            (root / "b.o").write_bytes(chunk + other)
            (root / "c.o").write_bytes(chunk)
            os.link(root / "a.o", root / "hard.o")
            (root / "link.o").symlink_to(root / "b.o")
            rows = target_size.storage_estimate(directory)
            total = sum(rows.values(), collections.Counter())
            self.assertEqual(total["files"], 3)
            self.assertEqual(total["logical"], 5 * len(chunk))
            self.assertEqual(total["file_dedup"], 3 * len(chunk))
            self.assertEqual(total["chunk_dedup"], 2 * len(chunk))
            self.assertEqual(total["chunk_refs"], 5)
            self.assertEqual(total["unique_chunks"], 2)
            self.assertLess(total["combined"], total["compressed"])
            self.assertLess(total["combined"], total["chunk_dedup"])


if __name__ == "__main__":
    unittest.main()
