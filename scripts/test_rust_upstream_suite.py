"""Fast accounting and safety tests; no external source fetch or compiler execution."""
import hashlib
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import backend_audit
import rust_upstream_suite as suite


def result(rc=0, stderr=b"", stdout=b"", **fields):
    if fields:
        row = dict.fromkeys(backend_audit.FIELDS, 0)
        row.update(success=int(rc == 0), units=2, native=2 if rc == 0 else 0)
        row.update(fields)
        stderr += (backend_audit.PREFIX + " " + " ".join(f"{k}={v}" for k, v in row.items()) + "\n").encode()
    return {"rc": rc, "stdout": stdout, "stderr": stderr, "seconds": .01, "timed_out": False}


RUN = {"mode": "run-pass"}
CHECK = {"mode": "check-pass"}
FAIL = {"mode": "compile-fail", "pattern": "cannot multiply"}
PANIC = {"mode": "run-fail", "pattern": "expected panic"}
MIXED_LOG = (b"zrust-codegen: unit: LLVM, zjit refused it: cast is not supported by zjit\n"
             b"zrust-codegen: unit: refused 1/1 in the unit: cast is not supported by zjit\n")


class UpstreamRunnerTests(unittest.TestCase):
    def test_manifest_real_pin_and_unique_reviewed_paths(self):
        manifest = suite.load_manifest()
        self.assertEqual(manifest["revision"], "20fe935d50367c0ff8872c2ebfa050c5c99d9201")
        self.assertEqual(len(manifest["cases"]), 46)
        self.assertEqual(sum(bool(c.get("smoke")) for c in manifest["cases"]), 5)

    def test_missing_or_invalid_sha256_manifest_rejected(self):
        manifest = suite.load_manifest()
        with tempfile.TemporaryDirectory() as temp:
            file = Path(temp) / "manifest.json"
            for invalid in (None, "0" * 40, "g" * 64):
                row = manifest["cases"][0]
                if invalid is None:
                    row.pop("sha256", None)
                else:
                    row["sha256"] = invalid
                file.write_text(json.dumps(manifest))
                with patch.object(suite, "MANIFEST", file):
                    with self.assertRaisesRegex(ValueError, "invalid or duplicate reviewed case"):
                        suite.load_manifest()

    def test_reviewed_hash_mismatch_and_symlink_rejected(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            p = root / "tests/ui/example.rs"
            p.parent.mkdir(parents=True)
            raw = b"//@ run-pass\nfn main(){}\n"
            p.write_bytes(raw)
            row = {"path": "tests/ui/example.rs", "sha256": hashlib.sha256(raw).hexdigest()}
            self.assertEqual(suite.verify_case(root, row)[0], p)
            p.write_text("changed")
            with self.assertRaises(ValueError):
                suite.verify_case(root, row)
            p.unlink()
            p.symlink_to(root / "missing")
            with self.assertRaises(ValueError):
                suite.verify_case(root, row)

    def test_unowned_checkout_refused_without_git_mutation(self):
        with tempfile.TemporaryDirectory() as temp, patch.object(suite, "git") as git:
            with self.assertRaisesRegex(ValueError, "not an owned"):
                suite.prepare_checkout(Path(temp), suite.load_manifest())
            git.assert_not_called()

    def test_directives_fail_closed(self):
        self.assertIsNone(suite.unsupported_directive("//@ run-pass\nfn main() {}", RUN))
        self.assertIn("unsupported", suite.unsupported_directive("//@ run-pass\n//@ aux-build: thing.rs", RUN))
        self.assertIn("unsupported", suite.unsupported_directive("//@ run-pass\n//@[opt] compile-flags: -O", RUN))
        self.assertIsNone(suite.unsupported_directive("//@ run-fail\n//@ needs-subprocess\n//@ error-pattern: expected panic", PANIC))
        self.assertIsNotNone(suite.unsupported_directive("//@ run-fail\n//@ error-pattern: wrong", PANIC))
        self.assertIsNone(suite.unsupported_directive("fn main(){} //~ ERROR cannot multiply", FAIL))
        self.assertIsNone(suite.unsupported_directive("fn main(){}\n//~^ ERROR cannot multiply", FAIL))
        self.assertIsNotNone(suite.unsupported_directive("//~^ ERROR different\n// cannot multiply", FAIL))
        self.assertIsNotNone(suite.unsupported_directive("//~| ERROR cannot multiply", FAIL))
        self.assertIsNotNone(suite.unsupported_directive("// no expected test mode", RUN))

    def test_debug_directive_is_explicit_and_not_arbitrary_flags(self):
        debug = {**RUN, "debug_info": True}
        source = "//@ run-pass\n//@ compile-flags:-g\nfn main() {}"
        self.assertIsNone(suite.unsupported_directive(source, debug))
        self.assertIn("unsupported", suite.unsupported_directive(source, RUN))
        self.assertIn("unsupported", suite.unsupported_directive(source.replace("-g", "-g -O"), debug))
        self.assertIn("missing reviewed", suite.unsupported_directive("//@ run-pass", debug))
        self.assertIn("unsupported", suite.unsupported_directive(source + "\n//@ compile-flags: -g", debug))
        self.assertIn("-g", suite.case_flags(debug, Path("x.rs"), Path("output")))
        self.assertNotIn("-g", suite.case_flags(RUN, Path("x.rs"), Path("output")))

    def test_frontend_only_never_native(self):
        self.assertEqual(suite.accounting(CHECK, "auto", result())[0], "frontend-only")
        self.assertFalse(suite.accounting(CHECK, "auto", result(native=2))[2])
        self.assertFalse(suite.accounting(RUN, "auto", result())[2])

    def test_provider_accounting_complete_and_no_cache(self):
        self.assertEqual(suite.accounting(RUN, "auto", result(native=2))[0], "native")
        self.assertEqual(suite.accounting(RUN, "auto", result(native=2, llvm_helpers=1))[0], "native-cgu-llvm-services")
        self.assertFalse(suite.accounting(RUN, "auto", result(native=1, cache=1))[2])
        self.assertFalse(suite.accounting(RUN, "auto", result(native=1))[2])
        self.assertEqual(suite.accounting(RUN, "auto", result(stderr=MIXED_LOG, native=1, llvm_compile=1))[0], "mixed")
        self.assertFalse(suite.accounting(RUN, "zjit", result(stderr=MIXED_LOG, native=1, llvm_compile=1))[2])
        self.assertFalse(suite.accounting(RUN, "auto", result(stderr=MIXED_LOG.replace(b"1/1", b"1/2"), native=1, llvm_compile=1))[2])

    def test_strict_refusal_is_not_pass_and_json_unwrapped_once(self):
        raw = result(1, stderr=b"zrust-codegen: cast is not supported by zjit\n", native=1)
        message = "zrust: compilation refused\n" + raw["stderr"].decode()
        raw["stderr"] = (json.dumps({"level":"error", "message":message, "rendered":message})+"\n").encode()
        helpers = result(1, stderr=b"zrust-codegen: cast is not supported by zjit\n", native=1, llvm_load=1, llvm_helpers=1)
        self.assertEqual(suite.accounting(RUN, "zjit", helpers)[0], "strict-refused")
        compiled = result(1, stderr=b"zrust-codegen: cast is not supported by zjit\n", native=1, llvm_compile=1)
        self.assertEqual(suite.accounting(RUN, "zjit", compiled)[0], "unaccounted")
        row = suite.compare(RUN, (result(), result()), (raw, None), "zjit")
        self.assertEqual(row["status"], "FAIL")
        self.assertEqual(row["provider"], "strict-refused")
        self.assertEqual(row["audit"]["invocations"], 1)

    def test_semantic_output_and_panic_contract(self):
        b = result(native=2)
        self.assertEqual(suite.compare(RUN, (result(), result(stdout=b"a")), (b, result(stdout=b"a")), "auto")["status"], "PASS")
        self.assertEqual(suite.compare(RUN, (result(), result(stdout=b"a")), (b, result(stdout=b"b")), "auto")["status"], "FAIL")
        panic = lambda thread, message: result(stderr=b"\nthread 'main' (%d) panicked at a.rs:1:2:\n%s\n" % (thread, message))
        self.assertEqual(suite.compare(RUN, (result(), panic(1, b"x")), (b, panic(22, b"x")), "auto")["status"], "PASS")
        self.assertEqual(suite.compare(RUN, (result(), panic(1, b"x")), (b, panic(1, b"y")), "auto")["status"], "FAIL")
        self.assertTrue(suite.runtime_expected(PANIC, result(101, stderr=b"expected panic")))
        self.assertFalse(suite.runtime_expected(PANIC, result(-11, stderr=b"expected panic")))
        self.assertFalse(suite.runtime_expected(PANIC, result(101, stderr=b"different")))

    def test_compile_fail_requires_actual_expected_diagnostic_parity(self):
        diagnostic = lambda code, message: (json.dumps({"level":"error", "code":{"code":code}, "message":message})+"\n").encode()
        baseline = result(1, stderr=diagnostic("E0369", "cannot multiply bool"))
        candidate = result(1, stderr=diagnostic("E0369", "cannot multiply bool"))
        self.assertEqual(suite.compare(FAIL, (baseline, None), (candidate, None), "zjit")["status"], "PASS")
        self.assertFalse(suite.compiled_expected(FAIL, result(1, stderr=diagnostic("E9999", "compiler failure"))))
        self.assertEqual(suite.compare(FAIL, (baseline, None), (result(1, stderr=diagnostic("E9999", "cannot multiply bool")), None), "auto")["status"], "FAIL")

    def test_resource_guard_stops_before_work(self):
        with patch.object(suite.os, "getloadavg", return_value=(21, 10, 1)):
            self.assertIn("host load", suite.resource_reason((Path("/"),), 25, 20))
        with patch.object(suite.os, "getloadavg", return_value=(1, 1, 1)), patch.object(suite.shutil, "disk_usage") as disk:
            disk.return_value.free = 23 * 1024**3
            self.assertIn("free space", suite.resource_reason((Path("/"),), 25, 20))


if __name__ == "__main__":
    unittest.main()
