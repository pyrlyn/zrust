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

    def test_live_budget_reports_incremental_floor_without_double_counting(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session = root / "debug" / "incremental" / "crate-a" / "s-one-two-complete"
            session.mkdir(parents=True)
            graph = session / "dep-graph.bin"
            query = session / "query-cache.bin"
            products = session / "work-products.bin"
            executable = root / "example"
            for path, n in ((graph, 12), (query, 5), (products, 1), (executable, 28)):
                path.write_bytes(b"x" * n)
            # The first name visited can be outside incremental.
            (root / "earlier").hardlink_to(graph)
            (root / "symlink").symlink_to(query)
            # A misleading basename outside a session is not rustc session data.
            (root / "dep-graph.bin").write_bytes(b"log")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                result = target_size.main(["budget", str(root), "10"])
            self.assertEqual(1, result)
            rows = [line.split() for line in out.getvalue().splitlines()]
            graph_row = next(row for row in rows if row[-1] == "dep-graph.bin")
            expected = str(graph.stat().st_blocks * 512)
            self.assertEqual(["12", expected, "1", "dep-graph.bin"], graph_row)
            self.assertIn("18", next(row for row in rows if row[-1] == "live-session-floor"))
            self.assertIn("49", next(row for row in rows if row[-1] == "total"))
            self.assertIn("logical OVER; allocated OVER", out.getvalue())
            self.assertIn("live session data alone exceeds the logical budget", out.getvalue())

    def test_live_budget_reports_both_metrics_and_rejects_legacy_packed_data(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            session = root / "incremental" / "crate-a" / "s-one-two-complete"
            session.mkdir(parents=True)
            graph = session / "dep-graph.bin"
            graph.write_bytes(b"x")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(0, target_size.main(["budget", str(root)]))
                if graph.stat().st_blocks:
                    self.assertEqual(1, target_size.main(["budget", str(root), "1"]))
            self.assertIn("logical WITHIN; allocated WITHIN", out.getvalue())
            if graph.stat().st_blocks:
                self.assertIn("logical WITHIN; allocated OVER", out.getvalue())

            (session / "query-cache.bin.zrust").write_bytes(b"legacy pack")
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                self.assertEqual(1, target_size.main(["budget", str(root)]))
            self.assertIn("legacy packed session data present; not an active target", out.getvalue())

    def test_live_budget_rejects_empty_and_missing_targets(self):
        with tempfile.TemporaryDirectory() as directory:
            with contextlib.redirect_stdout(io.StringIO()) as out:
                self.assertEqual(1, target_size.main(["budget", directory]))
            self.assertIn("empty target; no build was measured", out.getvalue())
            with self.assertRaises(FileNotFoundError):
                target_size.main(["budget", str(Path(directory) / "missing")])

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
