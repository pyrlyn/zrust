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

    def test_no_hit_beyond_the_first_edge(self):
        graph = layout.Graph(("deep", 4), 2)
        graph.check("leaf-body", "reuse", 0, ["c0", "c2", "c3", "app"], 1)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-body", "compact", 0, ["c0", "app"], 3)
        with self.assertRaises(RuntimeError):
            graph.check("middle-body", "compact", 2, ["c2", "app"], 1)
        graph.check("middle-api", "compact", 2, ["c2", "c3", "app"], 0)

    def test_original_wide_counts_and_duplicate_records(self):
        graph = layout.Graph(("wide", 50), 2)
        graph.check("leaf-body", "compact", 0, ["c0", "app"], 38)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-body", "compact", 0, ["c0", "c0", "app"], 38)
        with self.assertRaises(RuntimeError):
            graph.check("leaf-api", "compact", 0, ["c0", "app"], 38)

    def test_paired_summary_ignores_rejected_attempts_and_order(self):
        rows = []
        self.assertEqual(len(set(layout.ORDERS)), 6)
        for scenario in layout.SCENARIOS:
            for i, order in enumerate(layout.ORDERS, 1):
                for arm in order:
                    value = i if arm == "compact" else 0
                    rows.append(dict(scenario=scenario, arm=arm, kept=i != 2, total=value, build=value,
                                     launch=0, rustc=0, hits=0, target_bytes=0, new_object_bytes=0))
        result = next(r for r in layout.summarize(rows) if r["metric"] == "total" and r["baseline"] == "reuse")
        self.assertEqual((result["n"], result["median"], result["lower"]), (5, 4, 0))
