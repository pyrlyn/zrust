import sys
import tempfile
import unittest
from pathlib import Path

import bench_growth


class GrowthBenchmark(unittest.TestCase):
    def test_shapes_use_what_they_say(self):
        self.assertEqual(bench_growth.dependencies("deep", 4), [[], [0], [1], [2]])
        self.assertEqual(bench_growth.dependencies("wide", 8), [[], [], [0], [0, 1], [0], [0, 1], [0], [0, 1]])
        self.assertEqual(bench_growth.dependencies("wide", 1), [[]])

    def test_the_answer_shows_a_stale_bottom_and_a_stale_dependent(self):
        uses = bench_growth.dependencies("deep", 3)
        # c0::f0(5) and c0::f1(5), by hand: k from 0 to 5 adds k + (k ^ f) + "k-f".len() + 3 * k.
        self.assertEqual(bench_growth.answer([[]], 1000, "m0"), f"m0 {(15 ^ 1000) + 15 + 15 + 18 + 45}\n")
        answers = {bench_growth.answer(uses, salt, "m0") for salt in range(1000, 1200)}
        self.assertEqual(len(answers), 200)
        # Both c0::run and c1::run read the edited function, so an old copy in either changes the sum.
        old, new = (int(bench_growth.answer(uses, salt, "m0").split()[1]) for salt in (1000, 1001))
        self.assertEqual(new - old, 2 * ((15 ^ 1001) - (15 ^ 1000)))

    def test_edits_are_cumulative_and_only_one_of_them_moves_lines(self):
        uses = bench_growth.dependencies("deep", 2)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bench_growth.generate(root, "deep", 2)
            bottom, app = root / "c0/src/lib.rs", root / "app/src/main.rs"
            original = bottom.read_text()
            state = dict(salt=1000, mark="m0")
            self.assertEqual(bench_growth.edit(root, uses, state, None, 1), bench_growth.answer(uses, 1000, "m0"))
            self.assertEqual(bottom.read_text(), original)
            bench_growth.edit(root, uses, state, "program", 2)
            self.assertEqual(bench_growth.edit(root, uses, state, "body", 3), bench_growth.answer(uses, 1003, "m2"))
            self.assertIn('"m2"', app.read_text())
            # The same length: nothing but the function's own code and the file's checksum can differ.
            self.assertEqual(len(bottom.read_text()), len(original))
            bench_growth.edit(root, uses, state, "line", 4)
            self.assertEqual(bottom.read_text().count("\n"), original.count("\n") + 1)

    def fixture_build(self, log_text, **options):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root / "app"
            binary.write_text("#!/bin/sh\nprintf 'm0 42\\n'\n")
            binary.chmod(0o700)
            cmd = [sys.executable, "-c", "import sys; sys.stderr.write(sys.argv[1])", log_text]
            return bench_growth.build(root, (cmd, None, binary), root / "build.log", "m0 42\n", **options)

    def test_successful_compile_without_backend_audit_does_not_count(self):
        with self.assertRaisesRegex(RuntimeError, "missing backend audit"):
            self.fixture_build("   Compiling app v0.1.0\n")

    def test_a_native_audit_counts_without_an_exact_compile_count(self):
        audit = ("zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 "
                 "llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0\n")
        row = self.fixture_build("   Compiling c0 v0.1.0\n   Compiling app v0.1.0\n" + audit)
        self.assertEqual(row["rustc"], 2)

    def test_noop_may_have_no_backend_audit(self):
        row = self.fixture_build("", require_audit=False)
        self.assertEqual(row["rustc"], 0)

    def test_files_with_two_names_count_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            target = Path(tmp) / "target"
            target.mkdir()
            (target / "a").write_bytes(b"12345")
            (target / "b").hardlink_to(target / "a")
            self.assertEqual(bench_growth.target_bytes(Path(tmp)), 5)

    def test_arguments(self):
        self.assertEqual(bench_growth.shapes("wide:50,deep:2"), [("wide", 50), ("deep", 2)])
        for text in ("wide", "round:5", "wide:0", "wide:x"):
            with self.assertRaises(ValueError):
                bench_growth.shapes(text)


if __name__ == "__main__":
    unittest.main()
