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

    def test_collected_items_are_not_counted_twice(self):
        line = "time:   {}; rss:   1MB ->   2MB (   +1MB)\t{}\n".format
        library = "".join(line(*p) for p in [("1.0", "monomorphization_collector_graph_walk"), ("0.5", "partition_and_assert_distinct_symbols"),
                                             ("2.0", "generate_crate_metadata"), ("3.0", "codegen_crate"), ("9.0", "unknown_pass")])
        phases = bench_cold.passes(library)
        self.assertEqual((phases["mono"], phases["metadata"], phases["codegen"]), (1.5, 0.5, 3.0))
        program = line("1.0", "monomorphization_collector_graph_walk") + line("3.0", "codegen_crate")
        self.assertEqual(bench_cold.passes(program)["codegen"], 2.0)

    def test_compilations_are_told_apart(self):
        kind = lambda text: bench_cold.unit_kind(text.split(), True)
        self.assertEqual(kind("--crate-name build_script_build --crate-type bin"), "build scripts")
        self.assertEqual(kind("--crate-name a --crate-type proc-macro"), "proc macros")
        self.assertEqual(kind("--crate-name syn --crate-type lib --cap-lints allow"), "host libraries")
        self.assertEqual(kind("--crate-name libc --crate-type lib --target t --cap-lints allow"), "third-party crates")
        self.assertEqual(kind("--crate-name hir --crate-type lib --target t"), "workspace crates")
        self.assertEqual(bench_cold.unit_kind("--crate-name syn --crate-type lib --cap-lints allow".split(), False), "third-party crates")
        self.assertEqual(kind("--crate-name app --crate-type bin --target t"), "program")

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
            (root / "target").mkdir()
            self.assertTrue((bench_cold.checkout(out, "jit", keep_target=True) / "target").exists())

    def test_a_changed_dependency_gets_another_source_in_the_manifest_and_the_lockfile(self):
        name, version = bench_cold.bench_lsp.CONFIG["dependency"]
        with tempfile.TemporaryDirectory() as tmp:
            home, root = Path(tmp) / "home", Path(tmp) / "jit"
            source = home / f"registry/src/index/{name}-{version}/src"
            source.mkdir(parents=True)
            (source / "lib.rs").write_text("pub fn a() {}\n")
            root.mkdir()
            (root / "Cargo.toml").write_text("[workspace]\n[patch.'crates-io']\n[profile.dev]\n")
            package = '[[package]]\nname = "{}"\nversion = "{}"\nsource = "registry"\nchecksum = "1"\n'
            (root / "Cargo.lock").write_text(package.format(name, version) + package.format("other", "1.0.0"))
            bench_cold.change_dependency(root, Path(tmp), home)
            lock = (root / "Cargo.lock").read_text()
            self.assertEqual(lock, f'[[package]]\nname = "{name}"\nversion = "{version}"\n' + package.format("other", "1.0.0"))
            changed = Path(tmp) / "changed" / name
            self.assertIn(f'''[patch.'crates-io']\n{name} = {{ path = "{changed}" }}\n[profile''', (root / "Cargo.toml").read_text())
            self.assertNotEqual((changed / "src/lib.rs").read_text(), "pub fn a() {}\n")
            self.assertEqual((source / "lib.rs").read_text(), "pub fn a() {}\n")
            with self.assertRaises(ValueError):
                bench_cold.change_dependency(root, Path(tmp), home)

    def test_summary_keeps_scenarios_and_modes_apart(self):
        rows = [dict(scenario=s, mode=m, rustc=2, build=v, total=v + 1) for s, m, v in
                [("sources", "jit", 1), ("sources", "jit", 3), ("sources", "nightly", 9)]]
        summary = bench_cold.summarize(rows)
        self.assertEqual([(s["mode"], s["total_median"], s["total_p95"]) for s in summary], [("jit", 3, 4), ("nightly", 10, 10)])


class QuietPairs(unittest.TestCase):
    def test_descendants_are_ignored_and_file_services_stay_visible(self):
        import bench_quiet
        lines = ["1 0 0.0 init", "9 7 600 /tools/rustc", "7 5 100 cargo", "5 1 20 python",
                 "11 1 18 /path/to/zig", "12 1 7.5 An Application", "13 1 112 fseventsd"]
        self.assertEqual(bench_quiet.activity(lines, 5), (25.5, 18, 112, 18))

    def test_load_decision_is_independent_of_benchmark_times(self):
        from bench_quiet import interrupted
        light = (1, 210, 65, 20, 0)
        busy = (2, 470, 115, 2, 0)
        self.assertFalse(interrupted([light, busy, light]))
        self.assertEqual(interrupted([light, busy, busy]), "sustained load")
        self.assertEqual(interrupted([light, (2, 280, 42, 13, 19)]), "other compiler")
        with self.assertRaises(RuntimeError):
            interrupted([])


class AnswerBenchmark(unittest.TestCase):
    def test_overlap_is_counted_once_across_workers_and_phases(self):
        from bench_answer import activity
        row = activity([(5, 8, 10, 11, 10), (1, 6, 7, 9, 20), (14, 15, 16, 18, 40)])
        self.assertEqual(row["object_bytes"], 70)
        self.assertEqual(row["active_s"], 14e-9)
        self.assertEqual(row["lower_s"], 8e-9)
        with self.assertRaises(ValueError):
            activity([(2, 1, 3, 4, 10)])

    def test_cold_rejects_hidden_hits_and_missing_processes(self):
        from bench_answer import check_cold
        row = dict(reused=0, cache=0, install=0, native=8, rustc=2, success=2)
        check_cold(row)
        for field in row:
            with self.subTest(field=field), self.assertRaises(RuntimeError):
                check_cold(row | {field: int(not row[field])})


if __name__ == "__main__":
    unittest.main()
