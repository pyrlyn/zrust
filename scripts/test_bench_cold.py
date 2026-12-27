from contextlib import redirect_stdout
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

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

    def test_critical_edges_keep_metadata_and_full_releases_apart(self):
        data = [unit(0, 2, 4, frontend=1, rmeta=[1]), unit(1, 3.25, 2, full=[2]),
                unit(2, 5.75, 1), unit(3, 1, 3.25, full=[2])]
        first, second = bench_cold.critical_edges(bench_cold.critical_path(data))
        self.assertEqual((first["producer"]["i"], first["dependent"]["i"]), (0, 1))
        self.assertEqual((first["release"], first["milestone_source"]), ("rmeta", "cargo_frontend_end"))
        self.assertEqual((first["producer_milestone_s"], first["dependent_start_s"]), (3, 3.25))
        self.assertEqual((first["scheduler_slack_s"], first["execution_overlap_s"]), (.25, 2))
        self.assertEqual(first["release_overlap_s"], 0)
        self.assertEqual((second["producer"]["i"], second["dependent"]["i"]), (1, 2))
        self.assertEqual((second["release"], second["milestone_source"]), ("full", "unit_end"))
        self.assertEqual((second["producer_milestone_s"], second["dependent_start_s"]), (5.25, 5.75))
        self.assertEqual((second["scheduler_slack_s"], second["execution_overlap_s"]), (.5, 0))

    def test_starting_before_the_milestone_is_not_scheduler_slack(self):
        data = [unit(0, 2, 4, frontend=1.5, rmeta=[1]), unit(1, 3.25, 4)]
        edge, = bench_cold.critical_edges(bench_cold.critical_path(data))
        self.assertIsNone(edge["scheduler_slack_s"])
        self.assertEqual(edge["release_overlap_s"], .25)
        self.assertEqual(edge["execution_overlap_s"], 2.75)

    def test_missing_or_invalid_frontend_never_fabricates_a_milestone(self):
        for sections, reason in [
            (None, "missing_frontend"),
            ([["frontend", {}]], "missing_frontend"),
            ([["frontend", {"end": "1"}]], "invalid_frontend"),
            ([["frontend", {"end": 5}]], "invalid_frontend"),
            ([["frontend", {"end": float("nan")}]], "invalid_frontend"),
            (["bad"], "invalid_frontend"),
        ]:
            with self.subTest(sections=sections):
                producer = unit(0, 2, 4, rmeta=[1])
                producer["sections"] = sections
                # The fallback is suitable for path ordering, not for reporting a real release point.
                edge, = bench_cold.critical_edges(bench_cold.critical_path([producer, unit(1, 3, 4)]))
                self.assertEqual((edge["release"], edge["milestone_source"]), ("rmeta", reason))
                self.assertEqual(edge["producer_finish_s"], 6)
                for field in ("producer_milestone_s", "scheduler_slack_s", "release_overlap_s"):
                    self.assertIsNone(edge[field])
                self.assertEqual(edge["execution_overlap_s"], 3)

    def test_empty_or_cyclic_data_does_not_produce_a_critical_chain(self):
        self.assertRaisesRegex(ValueError, "no timed units", bench_cold.critical_path, [])
        self.assertRaisesRegex(ValueError, "cyclic", bench_cold.critical_path,
                               [unit(0, 0, 1, full=[1]), unit(1, 1, 1, full=[0])])

    def test_timing_retention_preserves_html_and_exact_embedded_json(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            report = root / "source-cargo-timing.html"
            raw = '[\r\n  {"name": "a];b", "i": 9}\r\n]'
            original = f"header\r\nconst UNIT_DATA = {raw};\r\nconst OTHER = [];".encode()
            report.write_bytes(original)
            self.assertEqual(bench_cold.timing_data(report), [{"name": "a];b", "i": 9}])
            self.assertEqual(list(root.iterdir()), [report])
            retained = root / "timings" / "jit"
            self.assertEqual(bench_cold.timing_data(report, retained), [{"name": "a];b", "i": 9}])
            report.unlink()
            self.assertEqual((retained / "cargo-timing.html").read_bytes(), original)
            self.assertEqual((retained / "unit-data.json").read_bytes(), raw.encode())

    def test_opt_in_retains_artifacts_without_adding_builds_or_timing_rows(self):
        def fake_run(out, retain):
            data = [unit(0, 0, 2, frontend=1, rmeta=[1]), unit(1, 1.25, 2)]
            calls = []

            def sample(base, mode, scenario, index, config, *, timings=False):
                calls.append((mode, scenario, index, timings))
                root = base / mode
                root.mkdir()
                if timings:
                    report = root / "target/cargo-timings/cargo-timing-probe.html"
                    report.parent.mkdir(parents=True)
                    report.write_text(f"const UNIT_DATA = {json.dumps(data)};")
                row = dict(mode=mode, scenario=scenario, round=index, rustc=2, build=1, total=2)
                return row, root, root / "unused"

            argv = ["bench-cold", "--checkout", "/unused", "--out", str(out), "--rounds", "1"]
            if retain:
                argv.append("--keep-timings")
            with patch.object(sys, "argv", argv), \
                    patch.object(bench_cold.bench_lsp, "prepare"), \
                    patch.object(bench_cold.bench_lsp, "config"), \
                    patch.object(bench_cold, "sample", side_effect=sample), \
                    patch.object(bench_cold, "instrument", return_value=([], None)), \
                    redirect_stdout(io.StringIO()):
                bench_cold.main()
            self.assertFalse((out / "jit").exists())
            self.assertFalse((out / "nightly").exists())
            return calls

        with tempfile.TemporaryDirectory() as tmp:
            plain, keep = Path(tmp) / "plain", Path(tmp) / "keep"
            self.assertEqual(fake_run(plain, False), fake_run(keep, True))
            for name in ("cold.csv", "units.csv", "summary.json"):
                self.assertEqual((plain / name).read_bytes(), (keep / name).read_bytes())
            self.assertFalse((plain / "timings").exists())
            for mode in ("nightly", "jit"):
                retained = keep / "timings" / mode
                self.assertTrue((retained / "cargo-timing.html").exists())
                self.assertTrue((retained / "unit-data.json").exists())
                edge, = json.loads((retained / "critical-edges.json").read_text())
                self.assertEqual((edge["release"], edge["scheduler_slack_s"]), ("rmeta", .25))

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

    def test_forge_config_uses_the_wrapper_and_no_store(self):
        with tempfile.TemporaryDirectory() as tmp:
            out, forge = Path(tmp) / "out", Path(tmp) / "forge"
            out.mkdir()
            (out / "wrapper").write_text("#!/bin/sh\n")
            (forge / "bin").mkdir(parents=True)
            (forge / "bin/forge").write_text("forge")
            (forge / "backend").mkdir()
            with patch.object(bench_cold.bench_lsp, "toolchain_rustc", return_value="/rust/1.101.0/bin/rustc"):
                cmd, env, binary = bench_cold.extra_config(out, "forge", forge, 6)
                stable, _, _ = bench_cold.extra_config(out, "stable", forge, 6)
            self.assertEqual(cmd[0], forge / "bin/forge")
            self.assertIn("--no-store", cmd)
            self.assertEqual(env["FORGE_POWER"], "max")
            self.assertEqual(env["FORGE_JOBS"], "6")
            self.assertEqual(env["RUSTUP_TOOLCHAIN"], "1.101.0")
            self.assertEqual(env["FORGE_RUSTC"], "/rust/1.101.0/bin/rustc")
            self.assertTrue(str(binary).endswith("debug/rust-analyzer"))
            self.assertEqual(Path(stable[0]).name, "cargo")
            self.assertNotIn("--no-store", stable)

    def test_forge_and_stable_join_the_sources_rotation(self):
        def sample(base, mode, scenario, index, config, *, timings=False):
            calls.append((mode, scenario, index, timings))
            root = base / mode
            root.mkdir(exist_ok=True)
            if timings:
                report = root / "target/cargo-timings/cargo-timing-probe.html"
                report.parent.mkdir(parents=True, exist_ok=True)
                report.write_text('const UNIT_DATA = [{"i": 0, "name": "u", "version": "1", "mode": "todo",'
                                  '"target": "", "start": 0, "duration": 1, "unblocked_units": [],'
                                  '"unblocked_rmeta_units": []}];')
            return dict(mode=mode, scenario=scenario, round=index, rustc=2, build=1, total=2), root, root / "unused"

        with tempfile.TemporaryDirectory() as tmp:
            out, forge = Path(tmp) / "out", Path(tmp) / "forge"
            forge.mkdir()
            calls = []
            argv = ["bench-cold", "--checkout", "/unused", "--out", str(out), "--rounds", "1",
                    "--jobs", "6", "--forge", str(forge)]
            with patch.object(sys, "argv", argv), \
                    patch.object(bench_cold.bench_lsp, "prepare"), \
                    patch.object(bench_cold.bench_lsp, "config", return_value=(["cargo"], {}, Path("bin"))), \
                    patch.object(bench_cold, "extra_config", return_value=(["forge"], {}, Path("bin"))), \
                    patch.object(bench_cold.bench_cargo, "verify_forge"), \
                    patch.object(bench_cold, "record_host"), \
                    patch.object(bench_cold, "sample", side_effect=sample), \
                    patch.object(bench_cold, "instrument", return_value=([], None)), \
                    redirect_stdout(io.StringIO()):
                (forge / "manifest.json").write_text(json.dumps(
                    {"git_sha": "8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9", "version": "v0.2.4"}))
                bench_cold.main()
            timed = [(m, s, i) for m, s, i, timings in calls if not timings]
            self.assertEqual([m for m, _, _ in timed], ["nightly", "jit", "forge", "stable"])

    def test_summary_keeps_scenarios_and_modes_apart(self):
        rows = [dict(scenario=s, mode=m, round=r, rustc=2, build=v, total=v + 1) for s, m, r, v in
                [("sources", "jit", 1, 1), ("sources", "jit", 2, 3), ("sources", "nightly", 1, 9), ("sources", "nightly", 2, 9)]]
        summary = bench_cold.summarize(rows)
        self.assertEqual([(s["mode"], s["runs"], s["total_median"], s["total_p95"]) for s in summary],
                         [("jit", 2, 3, 4), ("nightly", 2, 10, 10)])

    def test_summary_refuses_a_missing_or_repeated_run(self):
        rows = [dict(scenario=s, mode=m, round=r, rustc=2, build=1.0, total=2.0)
                for r in (1, 2) for s, m in (("sources", "nightly"), ("sources", "jit"), ("crates", "jit"))]
        self.assertEqual(len(bench_cold.summarize(rows)), 3)
        for broken in (rows[:-1], rows + [rows[0]], [r for r in rows if (r["mode"], r["round"]) != ("nightly", 1)]):
            with self.subTest(broken=broken), self.assertRaisesRegex(ValueError, "missing or repeated"):
                bench_cold.summarize(broken)


if __name__ == "__main__":
    unittest.main()
