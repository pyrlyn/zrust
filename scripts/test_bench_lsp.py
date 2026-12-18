import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from bench_lsp import account, edit, CONFIG, WRAPPER


class EditorBenchmark(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.log = self.root / "1.log"
        self.log.touch()
        self.reuse = self.root / "1.reuse"
        self.reuse.write_text("zrust: demo: reused 1 of 2 codegen units from the incremental cache\n")

    def test_live_log_preserves_jobserver_fds_and_status(self):
        wrapper = self.root / "wrapper"
        wrapper.write_text(WRAPPER)
        wrapper.chmod(0o700)
        (self.root / "token").write_text("job")
        result = subprocess.run(
            ["sh", "-c", 'exec 3<token; exec ./wrapper "$@"', "sh", "sh", "-c",
             "cat <&3; echo diagnostic >&2; exit 17", "sh", "--emit=link"],
            cwd=self.root, capture_output=True, env=dict(os.environ, LIVE=str(self.root)), timeout=10)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (17, b"job", b"diagnostic\n"))
        self.assertIn(b"diagnostic\n", [p.read_bytes() for p in self.root.glob("*.log")])

    def test_missing_report_requires_full_reuse(self):
        with self.assertRaises(RuntimeError):
            account(self.root, "jit", "body")
        self.reuse.write_text("zrust: demo: reused 2 of 2 codegen units from the incremental cache\n")
        (self.root / "2.reuse").write_text("zrust: lib: reused 0 of 1 codegen units from the incremental cache\n")
        other = self.root / "2.log"
        other.write_text("zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 "
                         "llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0\n")
        result = account(self.root, "jit", "body")
        self.assertEqual((result["rustc"], result["reused"], result["native"]), (2, 2, 1))
        other.write_text(other.read_text().replace("llvm_inspect=0", "llvm_inspect=1"))
        with self.assertRaises(RuntimeError):
            account(self.root, "jit", "body")

    def test_metadata_probe_rejection_is_visible(self):
        self.log.unlink()
        (self.root / "1.probe").write_text("zrust: cannot determine Cargo profile from --out-dir probe")
        with self.assertRaises(RuntimeError):
            account(self.root, "jit", "noop")

    def test_each_change_has_an_observable_marker_and_revert_restores_sources(self):
        snapshot = self.root / "snapshot"
        for path, contents in [(CONFIG["body"][0], CONFIG["body"][1]), (CONFIG["api"], "pub fn original() {}")]:
            for root in (self.root, snapshot):
                (root / path).parent.mkdir(parents=True)
                (root / path).write_text(contents)
        markers = [edit(self.root, snapshot, step, i)
                   for i, step in enumerate(["body", "body", "api", "feature", "revert"])]
        self.assertEqual(markers, ["-zr0", "-zr1", "-api73-false", "-api73-true", ""])
        for path in (CONFIG["body"][0], CONFIG["api"]):
            self.assertEqual((self.root / path).read_bytes(), (snapshot / path).read_bytes())

    def test_hir_ty_api_edit_is_in_the_library_root(self):
        snapshot = self.root / "snapshot"
        library = "crates/hir-ty/src/lib.rs"
        for path in (CONFIG["body"][0], CONFIG["api"], library):
            (snapshot / path).parent.mkdir(parents=True)
            (snapshot / path).write_text(CONFIG["body"][1])
        (self.root / library).parent.mkdir(parents=True)
        self.assertEqual(edit(self.root, snapshot, "hir-ty-api", 3), "")
        self.assertIn("pub const ZRUST_API: usize = 3;", (self.root / library).read_text())

    def test_a_private_edit_keeps_the_length_and_one_with_a_line_moves_the_rest(self):
        path, old, _ = CONFIG["private"]
        original = CONFIG["private_line"][0] + old + "\n"
        snapshot = self.root / "snapshot"
        for root in (self.root, snapshot):
            (root / path).parent.mkdir(parents=True)
            (root / path).write_text(original)
        for other in (CONFIG["body"][0], CONFIG["api"]):
            (snapshot / other).parent.mkdir(parents=True, exist_ok=True)
            (snapshot / other).write_text(CONFIG["body"][1])
        self.assertEqual(edit(self.root, snapshot, "private", 1), "")
        private = (self.root / path).read_text()
        self.assertNotEqual(private, original)
        self.assertEqual(len(private), len(original))
        edit(self.root, snapshot, "line", 1)
        self.assertEqual((self.root / path).read_text().count("\n"), original.count("\n") + 1)
