import tempfile
import unittest
from pathlib import Path

import bench_layout as layout


class LayoutTest(unittest.TestCase):
    def test_one_literal_per_edit_and_observable_calls(self):
        graph = layout.Graph(("deep", 8), 3)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            graph.generate(root)
            for scenario, delta in (("large-body", -1), ("large-api", 1), ("middle-body", -2),
                                    ("middle-api", 1), ("leaf-body", -2), ("leaf-api", 1)):
                before = int(graph.answer().split()[1])
                index, source = graph.edit(scenario, 1)
                path = root / f"c{index}/src/lib.rs"
                self.assertEqual(sum(a != b for a, b in zip(path.read_text(), source, strict=True)), 1)
                self.assertEqual(int(graph.answer().split()[1]) - before, delta)
                path.write_text(source)
            prior = graph.answer()
            graph.edit("stored-large-body", 1)
            self.assertNotEqual(prior, graph.answer())
            self.assertEqual(len(graph.salts), 1)
            self.assertEqual(set(graph.bias.values()), {1000})

    def test_transitive_reuse_and_stored_launcher(self):
        graph = layout.Graph(("deep", 4), 2)
        graph.check("leaf-body", "reuse", 0, ["c0"], 4)
        graph.check("stored-leaf-body", "adaptive", 0, ["c0", "app"], 3)
        graph.check("middle-body", "adaptive", 2, ["c2"], 2)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-body", "adaptive", 0, ["c0", "app"], 3)
        graph.check("middle-api", "adaptive", 2, ["c2", "c3", "app"], 0)

    def test_wide_counts_and_duplicate_records(self):
        graph = layout.Graph(("wide", 50), 2)
        graph.check("leaf-body", "adaptive", 0, ["c0"], 39)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-body", "adaptive", 0, ["c0", "c0"], 38)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-api", "adaptive", 0, ["c0", "app"], 38)

    def test_outside_activity_excludes_own_subtree(self):
        lines = ["1 0 4 init", "2 1 8 python3", "3 2 80 cargo", "4 3 90 rustc", "5 1 16 /bin/clang-21"]
        self.assertEqual(layout.bench_quiet.activity(lines, 2), (20, 16, 0, 16))

    def test_outside_compiler_or_sustained_pressure_rejects_the_triple(self):
        check = layout.bench_quiet.interrupted
        high = (0, 401, 90, 0, 0)
        self.assertFalse(check([high, (1, 200, 70, 0, 0), high]))
        self.assertEqual(check([high, high]), "sustained load")
        self.assertEqual(check([(0, 25, 15, 0, 10)]), "other compiler")

    def test_default_candidate_keeps_all_six_orders(self):
        from itertools import permutations
        arms = ("main", "reuse", "fixed")
        self.assertEqual(set(layout.orders(arms)), set(permutations(arms)))
        graph = layout.Graph(("deep", 200), 32)
        graph.check("stored-leaf-body", "fixed", 0, ["c0", "app"], 199)
        graph.check("large-api", "fixed", 199, ["c199", "app"], 0)

    def test_paired_summary_ignores_rejected_attempts_and_order(self):
        rows = []
        self.assertEqual(len(set(layout.orders(layout.ARMS))), 6)
        for scenario in layout.SCENARIOS:
            for i, order in enumerate(layout.orders(layout.ARMS), 1):
                for arm in order:
                    value = i if arm == "adaptive" else 0
                    rows.append(dict(scenario=scenario, arm=arm, kept=i != 2, total=value, build=value,
                                     launch=0, rustc=0, hits=0, target_bytes=0, new_object_bytes=0))
        result = next(r for r in layout.summarize(rows) if r["metric"] == "total" and r["baseline"] == "reuse")
        self.assertEqual((result["n"], result["median"], result["lower"]), (5, 4, 0))
