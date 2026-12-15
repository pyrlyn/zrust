import os
import tempfile
import unittest
from pathlib import Path

import bench_cold


def unit(index, start, duration, frontend=None, full=(), rmeta=()):
    sections = [["frontend", {"start": 0.0, "end": frontend}], ["codegen", {"start": frontend, "end": duration}]] if frontend else None
    return dict(i=index, name=f"u{index}", version="1", mode="todo", target="", start=start, duration=duration,
                sections=sections, unblocked_units=list(full), unblocked_rmeta_units=list(rmeta))


class ColdBenchmark(unittest.TestCase):
    def test_percentile_is_an_observation(self):
        self.assertEqual(bench_cold.percentile(range(1, 21), 95), 19)
        self.assertEqual(bench_cold.percentile([5], 95), 5)

    def test_order_rotates(self):
        self.assertEqual([bench_cold.order(["a", "b", "c"], i)[0] for i in range(4)], ["a", "b", "c", "a"])

    def test_critical_path_follows_metadata_and_whole_units(self):
        data = [unit(0, 0, 4, frontend=1, rmeta=[1]), unit(1, 1, 5, full=[2]), unit(2, 6, 1), unit(3, 0, 5.5, full=[2])]
        self.assertEqual([u["i"] for u in bench_cold.critical_path(data)], [0, 1, 2])
        self.assertEqual(bench_cold.breakdown("jit", data)[0]["codegen"], 3)

    def test_report_data_is_read_up_to_its_end(self):
        self.assertEqual(bench_cold.units('x const UNIT_DATA = [{"name": "a];b"}];\nconst OTHER = [];'), [{"name": "a];b"}])

    def test_a_checkout_gets_new_modification_times_and_no_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "snapshot").mkdir()
            source = out / "snapshot" / "lib.rs"
            source.write_text("fn main() {}")
            os.utime(source, (1, 1))
            (out / "jit" / "target").mkdir(parents=True)
            root = bench_cold.checkout(out, "jit")
            self.assertGreater((root / "lib.rs").stat().st_mtime, 1)
            self.assertFalse((root / "target").exists())

    def test_summary_keeps_scenarios_and_modes_apart(self):
        rows = [dict(scenario=s, mode=m, rustc=2, build=v, total=v + 1) for s, m, v in
                [("sources", "jit", 1), ("sources", "jit", 3), ("sources", "nightly", 9)]]
        summary = bench_cold.summarize(rows)
        self.assertEqual([(s["mode"], s["total_median"], s["total_p95"]) for s in summary], [("jit", 3, 4), ("nightly", 10, 10)])


if __name__ == "__main__":
    unittest.main()
