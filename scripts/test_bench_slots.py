import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import bench_slots


class Variants(unittest.TestCase):
    def test_parse(self):
        self.assertEqual(bench_slots.parse_variant("main=base"), dict(name="main", install="base", jobs=16, env={}))
        self.assertEqual(bench_slots.parse_variant("cg8=candidate:12,ZRUST_CODEGEN_THREADS=8"),
                         dict(name="cg8", install="candidate", jobs=12, env={"ZRUST_CODEGEN_THREADS": "8"}))
        for text in ("x=other", "=base", "jit=base", "a=base:0", "a=base,PATH=/tmp", "a=base,ZRUST_X", "A=base"):
            with self.assertRaises(ValueError, msg=text):
                bench_slots.parse_variant(text)

    def test_config_keeps_variants_apart(self):
        with mock.patch.object(bench_slots.bench_lsp, "toolchain_rustc", return_value="/toolchain/bin/rustc"):
            out = Path("/out")
            cmd, env, binary = bench_slots.variant_config(out, bench_slots.parse_variant("a=candidate:8,ZRUST_CODEGEN_THREADS=2"))
            base_cmd, base_env, _ = bench_slots.variant_config(out, bench_slots.parse_variant("b=base"))
        self.assertEqual((cmd[0], cmd[1], cmd.count("-j8"), "-j16" in cmd), (Path("/out/native/bin/zrust"), "cargo", 1, False))
        self.assertEqual(base_cmd[0], Path("/out/base/bin/zrust"))
        self.assertIn("-j16", base_cmd)
        self.assertEqual((env["CARGO_TARGET_DIR"], env["ZRUST_CODEGEN_THREADS"], env["ZRUST_BACKEND"]), ("/out/a/target", "2", "zjit-debug"))
        self.assertNotIn("ZRUST_CODEGEN_THREADS", base_env)
        self.assertEqual(binary.parts[:4], ("/", "out", "a", "target"))


class Machine(unittest.TestCase):
    def test_foreign_skips_own_descendants(self):
        table = {1: (0, "/sbin/launchd", "", 0), 9: (1, "zsh", "zsh -c python3 bench_slots.py", 0),
                 10: (9, "python3", "python3 bench_slots.py", 0), 11: (10, "/x/cargo", "cargo build", 0),
                 12: (11, "/x/rustc", "rustc", 0), 20: (1, "zsh", "zsh", 0), 21: (20, "/y/zig", "zig build", 0),
                 22: (20, "python3", "python3 -B scripts/bench_answer.py", 0), 23: (20, "vim", "vim", 0),
                 24: (20, "/z/rust-analyzer", "rust-analyzer", 0)}
        self.assertEqual(bench_slots.foreign(table, 10), ["python3", "zig"])
        self.assertEqual(bench_slots.foreign(table, 20), ["cargo", "python3", "rustc", "zsh"])

    def test_owner_limits_to_another_agents_work(self):
        import re
        codex = "/Applications/ChatGPT.app/codex-cli/CodexCLI.app/Contents/MacOS/codex"
        table = {1: (0, "/sbin/launchd", "", 0), 5: (1, codex, codex + " app-server", 0), 6: (5, "zsh", "zsh", 0),
                 7: (6, "/z/zig", "zig build", 0), 8: (1, "zsh", "zsh", 0), 9: (8, "/x/cargo", "cargo", 0),
                 10: (1, "python3", "python3 bench_slots.py", 0), 11: (10, "/x/rustc", "rustc", 0)}
        owner = re.compile("codex")
        self.assertEqual(bench_slots.foreign(table, 10, owner), ["zig"])
        self.assertEqual(bench_slots.foreign(table, 10), ["cargo", "zig"])
        self.assertEqual(bench_slots.foreign({1: (0, "launchd", "", 0), 2: (1, "/x/cargo", "cargo", 0)}, 99, owner), [])
        # A benchmark of the owner's that waits for a quiet machine is not work; its editor server and anything of
        # its that keeps a processor busy are.
        waiting = {**table, 7: (6, "python3", "python3 -B scripts/bench_quiet.py bench_answer", 0.3)}
        self.assertEqual(bench_slots.foreign(waiting, 10, owner), [])
        busy = {**waiting, 12: (6, "python3", "python3 -", 95.0), 13: (6, "/r/rust-analyzer", "rust-analyzer", 0)}
        self.assertEqual(bench_slots.foreign(busy, 10, owner), ["python3", "rust-analyzer"])

    def test_watch_samples_a_row_shorter_than_a_second(self):
        import re
        table = {1: (0, "/sbin/launchd", "", 0), 5: (1, "codex", "codex app-server", 0), 6: (5, "/z/zig", "zig build", 0),
                 8: (1, "zsh", "zsh", 0), 9: (8, "/x/cargo", "cargo", 0), 10: (1, "python3", "python3 bench_slots.py", 0)}
        with mock.patch.object(bench_slots, "processes", return_value=table):
            with bench_slots.Watch(re.compile("codex"), own=10) as watch:
                pass
        self.assertEqual((watch.seen, watch.blocked), ({"cargo", "zig"}, {"zig"}))

    def test_every_step_waits_for_a_quiet_machine(self):
        events = []
        variant = bench_slots.parse_variant("a=base")

        def gate():
            events.append("wait")
            return 3.0

        def row(out, variant, step, index, config, owner):
            events.append(step)
            return dict(step=step)

        with mock.patch.object(bench_slots, "row", row), \
                mock.patch.object(bench_slots.bench_cold, "checkout", lambda out, name: events.append("checkout")), \
                mock.patch.object(bench_slots.shutil, "rmtree", lambda path: events.append("remove")):
            rows = list(bench_slots.variant_rows(Path("/out"), variant, 1, ["cold", "noop", "body"], None, None, gate))
        self.assertEqual(events, ["checkout", "wait", "cold", "wait", "noop", "wait", "body", "remove"])
        self.assertEqual([r["waited"] for r in rows], [3.0, 3.0, 3.0])

    def test_processes_lists_this_one(self):
        self.assertIn(os.getpid(), bench_slots.processes())


class Results(unittest.TestCase):
    def test_codegen_trace(self):
        with tempfile.TemporaryDirectory() as tmp:
            live = Path(tmp)
            unit = "/t/debug/deps/hir_ty-0a1b.hir_ty.9f3e-cgu.{}.rcgu.zrmir"
            (live / "codegen.1").write_text(f"start 100.0\nargs --threads 3 --helpers h --in {unit.format(0)} {unit.format(1)} "
                                            "--out x y --stdin\nreal 2.00\nuser 3.00\nsys 1.00\nend 102.0\n")
            (live / "codegen.2").write_text("start 101.5\nargs --threads 1 --in /t/build/proc-macro2/c4/out/"
                                            "build_script_build-c4.build_script_build.77-cgu.0.rcgu.zrmir --out x\n"
                                            "real 0.5\nuser 0.4\nsys 0.1\nend 102.0\n")
            rows = bench_slots.codegen_trace(live)
            self.assertEqual([(r["crate"], r["start"], r["end"], r["threads"], r["units"], r["busy"]) for r in rows],
                             [("hir_ty", 0.0, 2.0, 3, 2, 2.0), ("build_script_build", 1.5, 2.0, 1, 1, 1.0)])
            (live / "codegen.3").write_text("start 1\n")
            with self.assertRaises(ValueError):
                bench_slots.codegen_trace(live)

    @unittest.skipUnless(os.access("/usr/bin/time", os.X_OK) and shutil.which("perl"), "the wrapper needs /usr/bin/time and perl")
    def test_trace_wrapper_keeps_status_and_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            live = Path(tmp)
            tool = live / "zrust-codegen"
            tool.write_text(bench_slots.CODEGEN_TRACE)
            tool.chmod(0o700)
            real = tool.with_suffix(".real")
            real.write_text("#!/bin/sh\ncat\nexit 7\n")
            real.chmod(0o700)
            done = subprocess.run([tool, "--threads", "2", "--in", "a", "--out", "b"], input=b"unit", capture_output=True,
                                  env=dict(os.environ, LIVE=tmp), timeout=20)
            self.assertEqual((done.returncode, done.stdout), (7, b"unit"))
            row, = bench_slots.codegen_trace(live)
            self.assertEqual((row["threads"], row["units"]), (2, 1))

    def test_row_fails_on_a_rejected_probe(self):
        variant = bench_slots.parse_variant("main=base")
        sampled = dict(build=2.0, total=2.5, rejected=0)
        with mock.patch.object(bench_slots, "processes", return_value={}), \
                mock.patch.object(bench_slots.bench_lsp, "sample", side_effect=lambda *_: dict(sampled)):
            self.assertEqual(bench_slots.row(Path("/out"), variant, "cold", 1, None, None)["answer"], 0.5)
            sampled["rejected"] = 1
            with self.assertRaisesRegex(RuntimeError, "rejected 1 build script probes"):
                bench_slots.row(Path("/out"), variant, "cold", 1, None, None)

    def test_summary_leaves_out_disturbed_rows(self):
        rows = [dict(variant="a", step="cold", build=b, answer=0.2, total=b + 0.2, cpu=100, foreign=f, blocked=k)
                for b, f, k in ((10, "", ""), (12, "cargo", ""), (11, "", ""), (30, "zig", "zig"))]
        summary, = bench_slots.summarize(rows)
        self.assertEqual((summary["runs"], summary["others"], summary["build_median"], summary["build_min"], summary["build_max"]),
                         (3, 1, 11, 10, 12))


if __name__ == "__main__":
    unittest.main()
