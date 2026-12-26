import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from bench_rebuild import WRAPPER, crate_type, passes, program_version, summary
from sample_areas import areas

# The shape of a macOS `sample` report: a waiting main thread, then the thread rustc compiles on.
REPORT = """Call graph:
    10 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
    + 10 start  (in dyld) + 1  [0x1]
    + ! 10 _RNvCs1_15rustc_interface4util4wait  (in librustc_driver.dylib) + 1  [0x1]
    9 Thread_2: rustc
    + 9 thread_start  (in libsystem_pthread.dylib) + 8  [0x1]
    + ! 9 _RNvNtCs1_15rustc_interface6passes28create_and_enter_global_ctxt  (in librustc_driver.dylib) + 1  [0x1]
    + ! : 6 _RNvNtCs1_18rustc_monomorphize32collect_and_partition_mono_items  (in librustc_driver.dylib) + 1  [0x1]
    + ! : | 2 _RNvNtCs1_10zrust_shim14early_metadata13upstream_list  (in libzrust_shim.dylib) + 1  [0x1]
    + ! : | 4 _RNvNtCs1_18rustc_monomorphize9collector  (in librustc_driver.dylib) + 1  [0x1]
    + ! : 3 _RINvCs1_13rustc_fs_util12link_or_copyCs2_10zrust_shim  (in libzrust_shim.dylib) + 1  [0x1]

Total number in stack (recursive counted multiple, when >=5):
"""


class RebuildTools(unittest.TestCase):
    def test_passes_reads_top_level_times(self):
        log = "time:   1.741; rss:  1GB ->  2GB (  +1GB)\ttotal\ntime:   0.648; rss:  1GB ->  1GB (  +0MB)\tcodegen_crate\n"
        self.assertEqual(passes(log), {"total": 1.741, "codegen_crate": 0.648})

    def test_crate_type_follows_its_flag(self):
        self.assertEqual(crate_type("rustc\n--crate-name\nx\n--crate-type\nlib\n--emit=link"), "lib")

    def test_wrapper_times_only_the_profiled_crates(self):
        with tempfile.TemporaryDirectory() as tmp:
            wrapper = Path(tmp, "wrapper")
            wrapper.write_text(WRAPPER)
            wrapper.chmod(0o700)

            def args(*rustc):
                done = subprocess.run([wrapper, "/bin/echo", *rustc], env=dict(os.environ, LIVE=tmp, PROFILE="rust_analyzer"),
                                      capture_output=True, text=True, timeout=300, check=True)
                return done.stdout.split()

            self.assertEqual(args("--crate-name", "rust_analyzer", "--emit=link")[-1], "-Ztime-passes")
            for other in (("--crate-name", "ide", "--emit=link"), ("--crate-name", "rust_analyzer", "--emit=dep-info,metadata"),
                          ("--crate-name", "rust_analyzer", "-vV")):
                self.assertNotIn("-Ztime-passes", args(*other), other)

    def test_summary_pairs_the_rounds(self):
        # As read back from rows.csv: strings, and an empty field where rustc printed no such pass.
        rows = [dict(variant=v, step=s, index=str(i), build=str(b), lib_total=str(t), reuse="edited: reused 3 of 4")
                for v, s, i, b, t in (("a", "cold", 0, 20.0, 3.0), ("b", "cold", 0, 19.0, 3.0),
                                      ("a", "body", 1, 2.0, 1.0), ("b", "body", 1, 1.5, 1.2),
                                      ("b", "body", 2, 3.5, 0.9), ("a", "body", 2, 3.0, 1.0),
                                      ("a", "body", 3, 2.5, 1.0), ("b", "body", 3, 2.0, ""))]
        build, total = summary(rows)
        self.assertEqual(build, dict(measure="build", base="a", candidate="b", rounds=3, base_median=2.5, base_min=2.0,
                                     base_max=3.0, candidate_median=2.0, candidate_min=1.5, candidate_max=3.5,
                                     paired=-0.5, faster=2))
        self.assertEqual((total["rounds"], total["candidate_median"], total["paired"], total["faster"]), (2, 1.05, 0.05, 1))

    def test_summary_refuses_a_missing_or_repeated_run(self):
        def row(variant, index):
            return dict(variant=variant, step="body", index=str(index), build="1.0")
        complete = [row(v, i) for i in (1, 2) for v in ("a", "b")]
        self.assertEqual(summary(complete)[0]["rounds"], 2)
        for rows in (complete[:-1], complete + [row("b", 2)], complete + [row("b", 3)]):
            with self.subTest(rows=rows), self.assertRaisesRegex(ValueError, "missing or repeated"):
                summary(rows)

    def test_the_program_must_carry_exactly_the_marker_of_its_round(self):
        with tempfile.TemporaryDirectory() as tmp:
            program = Path(tmp, "rust-analyzer")

            def says(line):
                program.write_text(f"#!/bin/sh\necho '{line}'\n")
                program.chmod(0o700)
                return program

            self.assertEqual(program_version(says("rust-analyzer 0.0.0-zr1 (ab4c80c 2026-12-07)"), "-zr1"),
                             "rust-analyzer 0.0.0-zr1 (ab4c80c 2026-12-07)")
            # A substring is not enough: round 1 must not accept round 10's program, nor the cold row any marker.
            for line, marker in (("rust-analyzer 0.0.0-zr10", "-zr1"), ("rust-analyzer 0.0.0-zr2", ""),
                                 ("rust-analyzer 0.0.0", "-zr1"), ("", "")):
                with self.subTest(line=line, marker=marker), self.assertRaises(RuntimeError):
                    program_version(says(line), marker)

    def test_areas_count_the_compiler_thread_and_nested_areas_in_both(self):
        found, total = areas([REPORT, REPORT])
        self.assertEqual(total, 9)
        self.assertEqual(found["item collection and partitioning"], 6)
        self.assertEqual(found["upstream generic lists: open and decode"], 2)
        self.assertEqual(found["reuse_object: link of each unchanged object"], 3)
        self.assertEqual(found["macro expansion"], 0)


if __name__ == "__main__":
    unittest.main()
