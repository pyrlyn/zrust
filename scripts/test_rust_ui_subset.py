"""Fast tests of the choice and the gate of the UI subset; nothing is fetched or compiled."""
import contextlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

import rust_ui_subset as subset
import rust_upstream_suite as suite

HASH = "0" * 64
A, B = "tests/ui/a.rs", "tests/ui/b/c.rs"


def row(path, auto="PASS", stock="PASS", strict="PASS", provider="native"):
    return {"path": path, "stock": {"status": stock, "reason": "it fails"},
            "auto": {"status": auto, "reason": "wrong", "provider": "native"},
            "zjit": {"status": strict, "reason": "wrong", "provider": provider}}


class SubsetTests(unittest.TestCase):
    def test_the_list_is_as_select_writes_it(self):
        text = subset.SUBSET.read_text()
        listed = subset.Subset(text)
        self.assertEqual(len(listed.cases), subset.COUNT)
        self.assertEqual(listed.text(), text)

    def test_the_list_fails_closed(self):
        for text in (f"{HASH}  tests/ui/../a.rs", f"{HASH}  src/a.rs", f"{HASH[1:]}  {A}", f"{HASH}  {A}\n{HASH}  {A}",
                     f"fails {A}: not listed", f"{HASH}  {A}\nskip {A}: listed", f"{HASH}  {A}\nfails {A}"):
            with self.assertRaises(ValueError):
                subset.Subset(text)

    def test_only_a_test_that_stays_in_its_process_is_eligible(self):
        ok = "//@ run-pass\n//@ edition: 2021\n//@ needs-unwind\nfn main() {}\n"
        self.assertTrue(subset.eligible(ok))
        self.assertEqual(suite.edition(ok), "2021")
        for line in ("//@ aux-build: a.rs", "//@ revisions: a b", "//@ compile-flags: -O", "//@ edition: 2015..2021",
                     "//@ only-linux"):
            self.assertFalse(subset.eligible(ok + line), line)
        for line in ("use std::fs::File;", "use std::{env, mem};", "std::process::exit(0);", 'extern "C" { fn f(); }',
                     "mod other;", 'include!("a");', "core::arch::asm!()", "extern crate libc;"):
            self.assertFalse(subset.eligible(ok + line), line)

    def test_spread_is_even_and_complete(self):
        self.assertEqual(subset.spread(list(range(10)), 5), [0, 2, 4, 6, 8])
        self.assertEqual(subset.spread([1, 2], 5), [1, 2])

    def test_only_output_that_repeats_is_compared(self):
        printed = lambda text: {"stdout": text, "stderr": b""}
        self.assertTrue(subset.same_every_time("fn main() {}", printed(b"a"), printed(b"a")))
        self.assertFalse(subset.same_every_time("fn main() {}", printed(b"0x1"), printed(b"0x2")))
        self.assertFalse(subset.same_every_time("use std::thread;", printed(b"a"), printed(b"a")))

    def test_a_threaded_failure_reports_the_candidate_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            listing = root / "ui-subset.txt"
            listing.write_text(f"{HASH}  {A}\n")
            driver = root / "zig-out/bin/zrust"
            driver.parent.mkdir(parents=True)
            driver.touch()
            args = SimpleNamespace(checkout=root / "upstream", out=root / "report", mode="auto",
                                   jobs=1, timeout=1, min_free_gib=1, max_load=1)
            audit = (b"zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 "
                     b"llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0")
            stock = {"rc": 0, "seconds": 0, "timed_out": False, "stdout": b"stock out", "stderr": b"stock stderr"}
            native = {**stock, "rc": 5, "stderr": b"native stderr"}
            build = {**stock, "stderr": audit}
            revision = "abc"
            with (patch.object(subset, "SUBSET", listing), patch.multiple(
                    suite, REPO=root, load_manifest=Mock(return_value={"nightly": "fixture", "revision": revision}),
                    checked=Mock(return_value=f"commit-hash: {revision}"), resource_reason=Mock(return_value=None),
                    prepare_checkout=Mock(), verify_case=Mock(return_value=(Path(A), "//@ run-pass\nuse std::thread;\nfn main() {}\n")),
                    run_case=Mock(side_effect=[(build, stock), (build, native)]),
                    execute=Mock(return_value=stock), git=Mock(return_value=revision)),
                  contextlib.redirect_stdout(io.StringIO())):
                self.assertEqual(subset.run(args), 1)
            reason = json.loads((args.out / "report.json").read_text())["rows"][0]["auto"]["reason"]
            self.assertIn("native stderr", reason)
            self.assertNotIn("stock stderr", reason)

    def test_gate(self):
        good = [row(A)] * 19
        self.assertEqual(subset.verdict(good, "auto", {})[2], [])
        self.assertEqual(len(subset.verdict([*good, row(B, "FAIL")], "auto", {})[2]), 1)
        self.assertEqual(subset.verdict([*good, row(B, "FAIL")], "auto", {B: "known"})[2], [])
        self.assertIn("passes", subset.verdict([*good, row(B)], "auto", {B: "known"})[2][0])
        self.assertIn("stock", subset.verdict([*good, row(B, stock="FAIL")], "auto", {})[2][0])
        self.assertIn("90%", subset.verdict([row(A), row(B, "FAIL")], "auto", {B: "known"})[2][0])

    def test_a_strict_refusal_is_a_gap_and_a_wrong_result_is_not(self):
        refused = row(B, strict="FAIL", provider="strict-refused")
        self.assertEqual(subset.verdict([refused], "zjit", {})[2], [])
        self.assertEqual(len(subset.verdict([row(B, strict="FAIL")], "zjit", {})[2]), 1)


if __name__ == "__main__":
    unittest.main()
