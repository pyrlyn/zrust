"""Exercise the installed runner with the stock compiler as the exit-status oracle."""
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

import backend_audit
from mir_common import FIXTURES, PROFILE, RUNNER, RUSTC, environment, events


class Mir(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.env = environment()

    def invoke(self, *args):
        return subprocess.run(args, cwd=self.root, env=self.env, capture_output=True, text=True, timeout=30)

    def source(self, text):
        src = self.root / "case.rs"
        src.write_text(text)
        return src

    def compare(self, src, expected, threshold=1, native=0):
        build = self.invoke(RUSTC, *PROFILE, src, "-o", "oracle")
        self.assertEqual(build.returncode, 0, build.stderr)
        stock = self.invoke("./oracle")
        self.assertEqual((stock.returncode, stock.stdout, stock.stderr), (expected, "", ""))
        for extra in (["--no-jit"], []):
            run = self.invoke(RUNNER, "--trace", f"--threshold={threshold}", *extra, src)
            self.assertEqual((run.returncode, run.stdout), (stock.returncode, stock.stdout), run.stderr)
            trace = events(run.stderr)
            times = [row["ns"] for _, row in trace]
            self.assertEqual(times, sorted(times))
            names = [name for name, _ in trace]
            self.assertEqual(names[:3], ["frontend_done", "prepared", "first_step"])
            self.assertEqual(names[-1], "result")
            data = dict(trace)
            self.assertEqual(data["result"]["status"], expected)
            self.assertEqual(data["result"]["native_calls"], 0 if extra else native)
            self.assertFalse(backend_audit.read(run.stderr.splitlines()))
            if extra:
                self.assertNotIn("jit_attempt", names)
                self.assertNotIn("native_return", names)
            elif native:
                self.assertEqual(names[3:-1], ["jit_attempt", "jit_done", "steady", "native_return"])
                self.assertEqual(data["jit_attempt"]["entries"], threshold)
                self.assertEqual(data["native_return"]["entry"], threshold + 1)
            else:
                self.assertEqual(names[3:-1], [])
        return data

    def test_hot_loop_and_high_threshold(self):
        self.compare(FIXTURES / "compute.rs", 74, 2, 19999)
        self.compare(FIXTURES / "compute.rs", 74, 20002)

    def test_boundary_values_and_second_native_call(self):
        data = self.compare(FIXTURES / "edges.rs", 57, native=2)
        self.assertEqual(data["native_return"]["arg"], 2**31 - 1)
        self.assertEqual(data["native_return"]["value"], -(2**31))

    def test_ineligible_function_is_never_attempted(self):
        # A Rust-ABI, two-argument function reaches the threshold, but no compilation is tried for it.
        data = self.compare(FIXTURES / "refused.rs", 46)
        self.assertNotIn("jit_attempt", data)

    def test_attempt_skips_a_hot_rust_function_for_the_c_leaf(self):
        run = self.invoke(RUNNER, "--trace", "--threshold=32", FIXTURES / "rust_first.rs")
        self.assertNotIn("JIT refused", run.stderr)
        self.compare(FIXTURES / "rust_first.rs", 190, 32, native=18)

    def test_runtime_rejects_executable_memory(self):
        # A private copy with hardened runtime and no JIT entitlement exercises
        # JitRuntime.add's real failure path without a test switch in the VM.
        hardened = self.root / "bin" / RUNNER.name
        hardened.parent.mkdir()
        shutil.copy2(RUNNER, hardened)
        (self.root / "lib").symlink_to(RUNNER.parents[1] / "lib")
        signed = self.invoke("codesign", "-f", "-s", "-", "--options", "runtime", hardened)
        self.assertEqual(signed.returncode, 0, signed.stderr)
        run = self.invoke(hardened, "--trace", "--threshold=1", FIXTURES / "edges.rs")
        self.assertEqual((run.returncode, run.stdout), (57, ""), run.stderr)
        self.assertIn("MapFailed", run.stderr)
        trace = events(run.stderr)
        self.assertEqual([k for k, _ in trace][3:], ["jit_attempt", "jit_done", "steady", "result"])
        self.assertEqual(dict(trace)["jit_done"]["ready"], 0)
        self.assertEqual(dict(trace)["result"]["native_calls"], 0)

    def test_cold_and_quiet(self):
        src = FIXTURES / "short.rs"
        self.compare(src, 42, 32)
        run = self.invoke(RUNNER, src)
        self.assertEqual((run.returncode, run.stdout, run.stderr), (42, "", ""))

    def test_compilation_on_last_call_is_not_execution(self):
        run = self.invoke(RUNNER, "--trace", "--threshold=1", FIXTURES / "short.rs")
        self.assertEqual(run.returncode, 42, run.stderr)
        trace = dict(events(run.stderr))
        self.assertEqual(trace["jit_done"]["ready"], 1)
        self.assertNotIn("native_return", trace)
        self.assertEqual(trace["result"]["native_calls"], 0)

    def test_concrete_generic_and_exit_identity(self):
        src = self.source("fn exit<T>(x:T)->T { x } fn main(){ if exit(true) { std::process::exit(exit(-1)) } }")
        self.compare(src, 255, 32)

    def test_nested_exit_short_circuits_caller(self):
        src = self.source("fn choose(x:i32)->i32 { if x==7 {std::process::exit(37)} x } "
                          "fn main(){std::process::exit(choose(7)+choose(3))}")
        self.compare(src, 37, 32)
        self.compare(self.source("fn main() {}"), 0)

    def test_rust_errors_never_enter_the_vm(self):
        for invalid, reason in [
            ('fn main(){let _: i32 = "x";}', "E0308"),
            ("fn main(){let mut x=0;let a=&x;x=2;std::process::exit(*a)}", "E0506"),
            ("fn main(){unsafe {std::ptr::read_volatile(&1);}}", "unsafe"),
        ]:
            run = self.invoke(RUNNER, "--trace", self.source(invalid))
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(reason, run.stderr)
            self.assertFalse(events(run.stderr))

    def test_unsupported_even_in_an_untaken_arm(self):
        src = self.source("fn f(x:i32)->i32{if x>0{x}else{x/3}}fn main(){std::process::exit(f(6))}")
        run = self.invoke(RUNNER, "--trace", src)
        self.assertEqual(run.returncode, 2)
        self.assertIn("unsupported MIR", run.stderr)
        self.assertNotIn("prepared", dict(events(run.stderr)))

    def test_dump_guard_and_no_application_artifact(self):
        # Both executables are deliberately unusable. This also observes the real rustc
        # invocation, independently of the VM's own counts and backend audit.
        spy = self.root / "observe"
        spy.write_text('#!/bin/sh\nset -eu\ntest "$ZRUST_CODEGEN" = /dev/null\n'
                       'test "$ZRUST_ZRMIR_ONLY" = 1\nprintf "%s\\n" "$@" | grep -qx -- -Clinker=/dev/null\n'
                       'exec "' + RUSTC + '" "$@"\n')
        spy.chmod(0o700)
        self.env["ZRUST_RUSTC"] = str(spy)
        run = self.invoke(RUNNER, "--no-jit", "--trace", FIXTURES / "compute.rs")
        self.assertEqual(run.returncode, 74, run.stderr)
        self.assertEqual(dict(events(run.stderr))["result"]["native_calls"], 0)
        self.assertFalse(backend_audit.read(run.stderr.splitlines()))
        self.assertEqual(list(self.root.iterdir()), [spy])


if __name__ == "__main__":
    unittest.main(verbosity=2)
