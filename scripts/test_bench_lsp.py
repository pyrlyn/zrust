import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from bench_lsp import account, edit, probe, CONFIG, WRAPPER

AUDIT = ("zrust-backend-audit-v1: success={success} units={units} native={native} cache=0 llvm_load=0 "
         "llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0\n")

# A language server that answers like rust-analyzer, with the version and the symbols it is given.
FAKE_SERVER = f"""#!{sys.executable}
import json, os, sys

def read():
    length = None
    while True:
        line = sys.stdin.buffer.readline()
        if not line:
            return None
        if not line.strip():
            break
        name, _, value = line.partition(b":")
        if name.strip().lower() == b"content-length":
            length = int(value)
    return json.loads(sys.stdin.buffer.read(length))

while (message := read()) is not None:
    method = message.get("method")
    if method == "exit":
        sys.exit(int(os.environ["FAKE_EXIT"]))
    if "id" not in message:
        continue
    result = dict(initialize=dict(capabilities={{}}, serverInfo=dict(name="rust-analyzer", version=os.environ["FAKE_VERSION"])),
                  shutdown=None)
    result["textDocument/documentSymbol"] = json.loads(os.environ["FAKE_SYMBOLS"])
    body = json.dumps(dict(jsonrpc="2.0", id=message["id"], result=result[method])).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\\r\\n\\r\\n" % len(body) + body)
    sys.stdout.buffer.flush()
"""


def vim_has_lsp_channels():
    if not shutil.which("vim"):
        return False
    found = subprocess.run(["vim", "--version"], capture_output=True, text=True).stdout
    return "+job" in found and "+channel" in found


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

    def test_stock_modes_do_not_require_a_zrust_audit(self):
        self.log.unlink()
        for mode in ("nightly", "forge", "stable"):
            with self.subTest(mode=mode):
                result = account(self.root, mode, "cold")
                self.assertEqual((result["rustc"], result["native"], result["llvm_compile"]), (0, 0, 0))

    def test_a_change_that_compiled_nothing_is_not_a_measurement(self):
        # Cargo found the old outputs fresh, or only metadata probes ran: no live audit backs the row.
        self.log.unlink()
        for probes in ((), ("1.probe",)):
            for name in probes:
                (self.root / name).write_text("")
            for step in ("cold", "body", "api", "feature", "revert"):
                with self.subTest(probes=probes, step=step), self.assertRaisesRegex(RuntimeError, "missing audit"):
                    account(self.root, "jit", step)

    def test_full_reuse_alone_is_not_an_audited_change(self):
        self.reuse.write_text("zrust: demo: reused 2 of 2 codegen units from the incremental cache\n")
        with self.assertRaisesRegex(RuntimeError, "missing audit"):
            account(self.root, "jit", "body")

    def test_empty_failed_or_doubled_audits_are_rejected(self):
        for text in (AUDIT.format(success=1, units=0, native=0), AUDIT.format(success=0, units=1, native=1),
                     AUDIT.format(success=1, units=1, native=0), AUDIT.format(success=1, units=1, native=1) * 2):
            self.log.write_text(text)
            with self.subTest(text=text), self.assertRaisesRegex(RuntimeError, "incomplete or non-native audit"):
                account(self.root, "jit", "body")
        self.log.write_text(AUDIT.format(success=1, units=1, native=1).replace(" cache=0", ""))
        with self.assertRaisesRegex(ValueError, "malformed"):
            account(self.root, "jit", "body")
        # The control: the same log with one native unit for the one unit not reused.
        self.log.write_text(AUDIT.format(success=1, units=1, native=1))
        self.assertEqual(account(self.root, "jit", "body")["native"], 1)

    def test_a_missing_reuse_report_is_an_error(self):
        self.reuse.unlink()
        self.log.write_text(AUDIT.format(success=1, units=1, native=1))
        with self.assertRaises(FileNotFoundError):
            account(self.root, "jit", "body")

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


@unittest.skipUnless(vim_has_lsp_channels(), "needs Vim with +job and +channel, as the benchmark does")
class EditorProbe(unittest.TestCase):
    """The real Vim client of the benchmark against a fake server: only the exact version, symbol and kind pass."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.server = self.root / "server"
        self.server.write_text(FAKE_SERVER)
        self.server.chmod(0o700)
        (self.root / "editor").mkdir()

    def ask(self, marker, version, symbols=None, exit_code=0, symbol="probe_jit_body_3"):
        symbols = [dict(name=symbol, kind=12)] if symbols is None else symbols
        for found in symbols:
            found.update(range=dict(start=dict(line=0, character=0), end=dict(line=0, character=1)))
            found["selectionRange"] = found["range"]
        env = dict(FAKE_VERSION=version, FAKE_SYMBOLS=json.dumps(symbols), FAKE_EXIT=str(exit_code))
        # Vim reports each rejection on the inherited stderr, which the test leaves visible.
        with patch.dict(os.environ, env):
            return probe(self.server, self.root / "editor", marker, symbol, self.root / "server.log")

    def rejects(self, *args, **kwargs):
        with self.assertRaisesRegex(RuntimeError, "Vim rejected the LSP response"):
            self.ask(*args, **kwargs)

    def test_the_expected_answer_passes(self):
        init, request, _, version = self.ask("-zr3", "0.0.0-zr3 (ab4c80c 2026-12-07)")
        self.assertEqual(version, "0.0.0-zr3 (ab4c80c 2026-12-07)")
        self.assertGreaterEqual(min(init, request), 0)
        self.assertEqual(self.ask("", "0.0.0")[3], "0.0.0")

    def test_a_program_from_another_round_is_rejected(self):
        self.rejects("-zr3", "0.0.0-zr2")
        self.rejects("-zr3", "0.0.0-zr30")
        self.rejects("-zr3", "0.0.0")
        # After a revert the marker must be gone.
        self.rejects("", "0.0.0-zr20")
        self.rejects("-api73-true", "0.0.0-api73-false")

    def test_a_wrong_symbol_or_kind_is_rejected(self):
        self.rejects("-zr3", "0.0.0-zr3", [dict(name="old_on_disk", kind=12)])
        self.rejects("-zr3", "0.0.0-zr3", [dict(name="probe_jit_body_3", kind=13)])
        self.rejects("-zr3", "0.0.0-zr3", [])
        self.rejects("-zr3", "0.0.0-zr3", [dict(name="probe_jit_body_3", kind=12), dict(name="other", kind=12)])

    def test_an_unclean_server_exit_is_rejected(self):
        with self.assertRaisesRegex(RuntimeError, "Vim failed"):
            self.ask("-zr3", "0.0.0-zr3", exit_code=1)
