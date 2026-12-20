"""Exercise the installed runner with the stock compiler as the exit-status oracle."""
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import backend_audit
import mir_resident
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

    def library(self, src, parser=None, leaf=None, *, consumers=(), direct=True):
        def package(folder, name, source, deps=()):
            folder.mkdir(exist_ok=True)
            manifest = f'[package]\nname="{name}"\nversion="0.0.0"\nedition="2024"\n[lib]\npath="lib.rs"\n'
            if deps:
                manifest += '[dependencies]\n'
                for path in deps:
                    manifest += f'{Path(path).name} = {{ path = "{path}" }}\n'
            (folder / "Cargo.toml").write_text(manifest)
            (folder / "lib.rs").write_text(source)

        package(self.root, "probe", src, ["parser"] if parser is not None else [])
        if parser is not None:
            deps = (["leaf"] if leaf is not None and direct else []) + list(consumers)
            package(self.root / "parser", "parser", parser, deps)
        if leaf is not None:
            package(self.root / "parser/leaf", "leaf", leaf)
        for name in consumers:
            package(self.root / "parser" / name, name, "pub fn accept(c: char) -> bool { leaf::accept(c) }", ["../leaf"])
        self.env["RUSTC"] = RUSTC
        self.lock_workspace()
        return self.root / "lib.rs"

    def lock_workspace(self):
        lock = self.invoke(Path(RUSTC).with_name("cargo"), "generate-lockfile", "--offline")
        self.assertEqual(lock.returncode, 0, lock.stderr)

    def predicate(self, root, *args):
        return subprocess.run([RUNNER, "--trace", "--manifest-path=Cargo.toml", "--package=probe",
                               f"--root=probe::{root}", *args], cwd=self.root, env=self.env,
                              capture_output=True, timeout=30)

    def test_library_root_repeat_and_edit(self):
        lib = self.library(r"""
            pub static UNUSED: i32 = 5;
            pub fn unrelated(p: *const bool) -> bool { unsafe { *p } }
            pub fn test(c: char) -> bool {
                matches!(c, '\0' | '\u{d7ff}' | '\u{e000}' | '\u{10ffff}')
            }
        """)
        expected = bytearray(0x110000 - 0x800)
        for i in (0, 0xd7ff, 0xd800, -1):
            expected[i] = 1
        for extra in ([], ["--no-jit"], ["--threshold=1112065"]):
            run = self.predicate("test", *extra)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertTrue(run.stdout == expected)
            trace = dict(events(run.stderr.decode()))
            self.assertEqual(trace["prepared"]["functions"], 1)
            self.assertEqual(trace["result"]["native_calls"], 0 if extra else len(expected) - 32)
            self.assertEqual("jit_attempt" in trace, not extra)
            if not extra:
                self.assertEqual(trace["native_return"]["entry"], 33)
        lib.write_text("pub fn test(c: char) -> bool { c == 'x' }")
        run = self.predicate("test", "--threshold=1")
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((len(run.stdout), sum(run.stdout), run.stdout[120]), (len(expected), 1, 1))
        self.assertFalse(list(self.root.rglob("libprobe*.rlib")))

    def test_library_guards_before_execution(self):
        lib = self.library("""
            pub fn wrong(c: i32) -> bool { c > 0 }
            pub fn bad(c: char) -> bool { if c == 'z' { nested(c) } else { false } }
            fn nested(c: char) -> bool { (unsafe { *(&c as *const char) }) == 'x' }
            pub static VALUE: char = 'x';
            pub fn uses_static(c: char) -> bool { c == VALUE }
            pub extern "C" fn foreign(_: u32) -> bool { true }
            pub fn nonlocal(c: char) -> bool { c.is_whitespace() }
            pub fn cast(c: char) -> bool { c as u32 == 4 }
            pub fn unsupported(c: char) -> bool { (c as u32) / 5 == 3 }
            pub fn generic<T>(_: T) -> bool { false }
            pub fn otherwise_ok(_: char) -> bool { true }
        """)
        for name, reason in [
            ("wrong", "ExpectedCharPredicate"), ("nested", "no public library function"),
            ("missing", "no public library function"), ("bad", "unsafe block"),
            ("nonlocal", "expected a local non-generic function"),
            ("generic", "expected a local non-generic function"),
            ("foreign", "expected a safe Rust function"), ("uses_static", "static reference"),
            ("unsupported", "unsupported library terminator `Assert`"), ("cast", "UnsupportedLocalType"),
        ]:
            with self.subTest(name=name):
                run = self.predicate(name)
                log = run.stderr.decode()
                self.assertNotEqual(run.returncode, 0, log)
                self.assertIn(reason, log)
                self.assertFalse(run.stdout)
                self.assertNotIn("prepared", dict(events(log)))
        # A bad borrow outside the chosen graph still fails rustc's whole-crate checks.
        lib.write_text(lib.read_text() + "fn broken(){let mut x=0;let a=&x;x=2;let _b=*a;}")
        run = self.predicate("otherwise_ok")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"E0506", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))

    def test_native_parser_return_edit_and_jit(self):
        # The dependency returns to a branch in MIR. Only the local leaf gets promoted.
        self.library("""
            pub fn check(c: char) -> bool {
                if parser::is_rust_whitespace(c) { true } else { local(c) }
            }
            fn local(c: char) -> bool { c == 'x' }
        """, parser="pub fn is_rust_whitespace(c: char) -> bool { c == 'a' }")
        flag = "--native=parser::is_rust_whitespace"
        for expected, extra in [(97, []), (98, ["--no-jit"])]:
            if extra:
                (self.root / "parser/lib.rs").write_text(
                    "pub fn is_rust_whitespace(c: char) -> bool { c == 'b' }")
            run = self.predicate("check", flag, *extra)
            self.assertEqual(run.returncode, 0, run.stderr)
            count = 0x110000 - 0x800
            self.assertEqual((len(run.stdout), sum(run.stdout)), (count, 2))
            self.assertEqual((run.stdout[expected], run.stdout[120]), (1, 1))
            trace = events(run.stderr.decode())
            data = dict(trace)
            self.assertEqual([name for name, _ in trace[:6]], [
                "frontend_done", "prepared", "native_bound", "first_step", "dependency_return", "first_result"])
            self.assertEqual(data["result"]["dependency_calls"], count)
            self.assertEqual(data["result"]["native_calls"], 0 if extra else count - 1 - 32)
            self.assertEqual("native_return" in data, not extra)
            self.assertFalse(list(self.root.rglob("libprobe*.rlib")))

    def test_native_request_is_explicit_and_typed(self):
        self.library("""
            pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }
            pub fn extra(c: char) -> bool { parser::other(c) }
            pub fn local(_: char) -> bool { true }
            pub fn lower(c: char) -> bool { c.is_lowercase() }
        """, parser="""
            pub fn is_rust_whitespace(_: char) -> bool { true }
            pub fn other(_: char) -> bool { true }
        """)
        self.env["ZRUST_MIR_NATIVE"] = "parser::is_rust_whitespace"
        flag = "--native=parser::is_rust_whitespace"
        deps = ["--mir-cache=mir", "--warm", "--recheck-deps"]
        native_recheck = ["--mir-cache=mir", "--warm", "--recheck", flag, "--adapter-cache=cache"]
        transitive = "--recheck-transitive=leaf"
        for name, args, reason in [
            ("check", [], "expected a local non-generic function"),
            ("check", [flag, flag], "usage:"),
            ("check", ["--mir-cache="], "usage:"),
            ("check", ["--mir-cache=mir", "--mir-cache=other"], "usage:"),
            ("check", ["--warm"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", "--warm"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", flag], "usage:"),
            ("check", ["--mir-cache=mir", "--recheck"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", "--resident"], "usage:"),
            ("check", [*native_recheck, "--resident"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", "--recheck", "--resident", "--resident"], "usage:"),
            ("check", ["--warm", "--recheck"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", "--recheck", "--recheck"], "usage:"),
            ("check", ["--mir-cache=mir", "--warm", "--recheck", flag], "usage:"),
            ("check", [*deps, flag, "--adapter-cache=cache"], "usage:"),
            ("check", [*deps, "--recheck"], "usage:"),
            ("check", [*deps, "--recheck", flag], "usage:"),
            ("check", [*deps, "--recheck", "--native=core-char", "--adapter-cache=cache"], "usage:"),
            ("check", [*native_recheck, "--recheck-deps", "--recheck-deps"], "usage:"),
            ("check", [*native_recheck, transitive], "usage:"),
            ("check", [*native_recheck, "--recheck-deps", "--recheck-transitive="], "usage:"),
            ("check", [*native_recheck, "--recheck-deps", transitive, transitive], "usage:"),
            ("check", [*native_recheck, "--recheck-deps", "--recheck-shared"], "usage:"),
            ("check", [*native_recheck, "--recheck-deps", transitive, "--recheck-shared", "--recheck-shared"], "usage:"),
            ("check", ["--adapter-cache=cache"], "usage:"),
            ("check", [flag, "--adapter-cache=cache", "--adapter-cache=other"], "usage:"),
            ("check", ["--native=parser::other"], "UnknownNativeImport"),
            ("check", ["--native=core-char"], "unsupported native import"),
            ("extra", [flag], "unsupported native import"),
            ("local", [flag], "not reachable"),
            ("lower", ["--native=core-char"], "not reachable"),
        ]:
            with self.subTest(name=name, args=args):
                run = self.predicate(name, *args)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(reason, run.stderr.decode())
                self.assertFalse(run.stdout or events(run.stderr.decode()))
        (self.root / "lib.rs").write_text(
            "pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }")
        for src in ["pub extern \"C\" fn is_rust_whitespace(_: char) -> bool { true }",
                    "pub fn is_rust_whitespace<T>(_: T) -> bool { true }",
                    "#[track_caller] pub fn is_rust_whitespace(_: char) -> bool { true }"]:
            with self.subTest(src=src):
                (self.root / "parser/lib.rs").write_text(src)
                run = self.predicate("check", flag)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(b"safe non-generic Rust fn(char) -> bool", run.stderr)
                self.assertFalse(run.stdout or events(run.stderr.decode()))

    def observe_compiler(self, pattern):
        # Count actual compilations independently of the runner's trace. Cargo and
        # toolchain probes also invoke rustc but do not carry the selected flag.
        log = self.root / "compiles"
        log.touch()
        spy = self.root / "observe"
        spy.write_text('#!/bin/sh\nset -eu\nfor arg do case "$arg" in\n'
                       f'  {pattern}) echo build >> "{log}"; break;;\n'
                       f'esac; done\nexec "{RUSTC}" "$@"\n')
        spy.chmod(0o700)
        self.env["ZRUST_RUSTC"] = str(spy)
        return spy, log

    def edit_preserving_mtime(self, path, old, new):
        # A timestamp-only cache would see the same size and modification time.
        original = path.stat()
        text = path.read_text()
        self.assertIn(old, text)
        path.write_text(text.replace(old, new))
        os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns))
        self.assertEqual(path.stat().st_size, original.st_size)

    def test_adapter_cache_tracks_dependencies_across_processes(self):
        parser = "pub fn is_rust_whitespace(c: char) -> bool { leaf::accept(c) || c == 'a' }"
        caller = "pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }"
        lib = self.library(caller, parser, "pub fn accept(c: char) -> bool { c == 'b' }")
        spy, log = self.observe_compiler("--crate-name=zrust_mir_adapter")
        cache = self.root / "cache"
        flags = ["--no-jit", "--native=parser::is_rust_whitespace", f"--adapter-cache={cache}"]

        def sweep(letters, hit):
            before = log.read_bytes()
            run = self.predicate("check", *flags)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual((len(run.stdout), sum(run.stdout)), (0x110000 - 0x800, len(letters)))
            self.assertTrue(all(run.stdout[ord(c)] == 1 for c in letters))
            bound = dict(events(run.stderr.decode()))["native_bound"]
            self.assertEqual((bound["cache_hit"], bound["cache_stored"]), (int(hit), int(not hit)))
            self.assertEqual(bound["build_ns"] == 0, hit)
            self.assertGreaterEqual(bound["cache_lookup_ns"], 0)
            self.assertGreaterEqual(bound["cache_store_ns"], 0)
            self.assertEqual(log.read_bytes(), before if hit else before + b"build\n")

        sweep("ab", False)
        self.assertEqual(cache.stat().st_mode & 0o777, 0o700)
        first, = cache.glob("*.zma")
        self.assertTrue(first.is_file() and not first.is_symlink())
        sweep("ab", True)
        lib.write_text("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) || c == 'x' }")
        sweep("abx", True)
        dep = self.root / "parser/lib.rs"
        self.edit_preserving_mtime(dep, "'a'", "'d'")
        sweep("bdx", False)
        previous = set(cache.glob("*.zma"))
        (self.root / "parser/leaf/lib.rs").write_text("pub fn accept(c: char) -> bool { c == 'e' }")
        sweep("dex", False)
        current, = set(cache.glob("*.zma")) - previous
        valid = current.read_bytes()
        for damage in (first.read_bytes(), valid[:8], valid[:-1] + bytes([valid[-1] ^ 1])):
            current.write_bytes(damage)
            sweep("dex", False)
            sweep("dex", True)

        # The compiler executable can change in place without changing its version output.
        spy.write_text(spy.read_text() + "# replacement wrapper\n")
        sweep("dex", False)
        sweep("dex", True)

        # A warm entry must never bypass a fresh check of the import's signature.
        before = log.read_bytes()
        dep.write_text("#[track_caller]\n" + dep.read_text())
        bad = self.predicate("check", *flags)
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn(b"safe non-generic Rust fn(char) -> bool", bad.stderr)
        self.assertFalse(bad.stdout or events(bad.stderr.decode()))
        self.assertEqual(log.read_bytes(), before)

    def test_adapter_cache_finds_a_proc_macro_dependency(self):
        # Cargo reports a proc-macro as a dylib only. The adapter still needs it to compile against the parser.
        self.library("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }",
                     parser="pub fn is_rust_whitespace(c: char) -> bool { c == leaf::letter!() }",
                     leaf="""
            extern crate proc_macro;
            #[proc_macro]
            pub fn letter(_: proc_macro::TokenStream) -> proc_macro::TokenStream { "'a'".parse().unwrap() }
        """)
        manifest = self.root / "parser/leaf/Cargo.toml"
        manifest.write_text(manifest.read_text() + "proc-macro = true\n")
        for hit in (False, True):
            with self.subTest(hit=hit):
                run = self.predicate("check", "--no-jit", "--native=parser::is_rust_whitespace", "--adapter-cache=cache")
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual((len(run.stdout), sum(run.stdout), run.stdout[ord("a")]), (0x110000 - 0x800, 1, 1))
                bound = dict(events(run.stderr.decode()))["native_bound"]
                self.assertEqual((bound["cache_hit"], bound["cache_stored"]), (int(hit), int(not hit)))

    @staticmethod
    def block_adapter_store(directory):
        # A non-empty directory forces both a cache miss and a failed atomic replace.
        entry, = directory.glob("*.zma")
        entry.unlink()
        (entry / "blocker").mkdir(parents=True)
        return entry

    def test_adapter_cache_publish_failure_keeps_the_result(self):
        self.library("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }",
                     parser="pub fn is_rust_whitespace(c: char) -> bool { c == 'a' }")
        flags = ["--no-jit", "--native=parser::is_rust_whitespace", "--adapter-cache=cache"]
        self.assertEqual(self.predicate("check", *flags).returncode, 0)
        self.block_adapter_store(self.root / "cache")
        run = self.predicate("check", *flags)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((len(run.stdout), sum(run.stdout), run.stdout[ord("a")]), (0x110000 - 0x800, 1, 1))
        self.assertIn(b"adapter cache not updated", run.stderr)
        bound = dict(events(run.stderr.decode()))["native_bound"]
        self.assertEqual((bound["cache_hit"], bound["cache_stored"]), (0, 0))

    def test_adapter_cache_refuses_untracked_native_archive(self):
        self.library("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }", parser="""
            #[link(name = "untracked_t64", kind = "static", modifiers = "-bundle")]
            unsafe extern "C" {}
            pub fn is_rust_whitespace(c: char) -> bool { c == 'a' }
        """)
        run = self.predicate("check", "--native=parser::is_rust_whitespace", "--adapter-cache=cache")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"UntrackedNativeLink", run.stderr)
        self.assertFalse(run.stdout or list(self.root.glob("cache/*.zma")))

    def check_private_store(self, flag, refusal, pattern, event, prefix, *extra):
        cache = self.root / "cache"
        real = self.root / "private"
        real.mkdir(mode=0o700)
        cache.symlink_to(real, target_is_directory=True)
        for path in (cache, real):
            if path == real:
                real.chmod(0o755)
            run = self.predicate("check", *extra, f"{flag}={path}")
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(refusal, run.stderr)
            self.assertFalse(run.stdout)
            self.assertNotIn(event, dict(events(run.stderr.decode())))
        self.assertFalse(list(real.iterdir()))
        cache.unlink()
        uncached = self.predicate("check", *(arg for arg in extra if arg != "--warm"))
        self.assertEqual(uncached.returncode, 0, uncached.stderr)
        self.assertFalse(cache.exists())

        def launch():
            run = self.predicate("check", *extra, f"{flag}={cache}")
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertTrue(run.stdout == uncached.stdout)
            return dict(events(run.stderr.decode()))[event]

        with ThreadPoolExecutor(max_workers=2) as pool:
            writers = [pool.submit(launch) for _ in range(2)]
            self.assertGreaterEqual(sum(w.result()[prefix + "_stored"] for w in writers), 1)
        entry, = cache.glob(pattern)
        self.assertEqual(cache.stat().st_mode & 0o777, 0o700)
        self.assertEqual(entry.stat().st_mode & 0o777, 0o600)
        self.assertEqual(launch()[prefix + "_hit"], 1)

        # Even an intact entry outside the store must not be followed or overwritten.
        backup = entry.rename(self.root / "outside")
        original = backup.read_bytes()
        entry.symlink_to(backup)
        self.assertEqual(launch()[prefix + "_stored"], 1)
        self.assertFalse(entry.is_symlink())
        self.assertTrue(backup.read_bytes() == original)

    def test_adapter_cache_private_directory_and_concurrent_publish(self):
        self.library("pub fn check(c: char) -> bool { c.is_lowercase() || c.is_uppercase() }")
        self.check_private_store("--adapter-cache", b"UnsafeAdapterCache", "*.zma",
                                 "native_bound", "cache", "--native=core-char")

    def test_mir_cache_private_directory_and_concurrent_publish(self):
        run = self.invoke(RUNNER, "--mir-cache=mir", FIXTURES / "short.rs")
        self.assertEqual(run.returncode, 2)
        self.assertIn("usage:", run.stderr)
        self.library("pub fn check(c: char) -> bool { c == 'q' }")
        self.check_private_store("--mir-cache", b"UnsafeMirCache", "*.zmc", "frontend_done", "mir")

    def test_warm_private_directory_and_concurrent_publish(self):
        self.library("pub fn check(c: char) -> bool { c == 'q' }")
        self.check_private_store("--mir-cache", b"UnsafeMirCache", "*.zmw", "frontend_done", "warm", "--warm")

    def checked_mir(self, letters, hit, *flags, root="check", cacheable=True):
        run = self.predicate(root, "--mir-cache=mir", *flags)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual((len(run.stdout), sum(run.stdout)), (0x110000 - 0x800, len(letters)))
        self.assertTrue(all(run.stdout[ord(c)] == 1 for c in letters))
        trace = dict(events(run.stderr.decode()))
        front = trace["frontend_done"]
        self.assertEqual((front["mir_hit"], front["mir_stored"], front["root_analyses"]),
                         (int(hit), int(cacheable and not hit), int(not hit)), run.stderr)
        self.assertEqual(front["export_ns"] == 0, hit)
        self.assertGreaterEqual(front["mir_lookup_ns"], 0)
        self.assertGreaterEqual(front["mir_store_ns"], 0)
        self.assertFalse(list(self.root.rglob("libprobe*.rlib")))
        return trace

    def test_mir_cache_tracks_compiler_inputs(self):
        self.library("""
            #![allow(unexpected_cfgs)]
            mod choice;
            const EXTRA: char = include!("extra.inc");
            const ENV: char = if option_env!("MIR_TEST_SET").is_some() { 'f' } else { 'e' };
            const CFG: char = if cfg!(changed) { 'h' } else { 'g' };
            pub fn check(c: char) -> bool { c == choice::C || c == EXTRA || c == ENV || c == CFG }
            pub fn other(c: char) -> bool { c == 'o' }
        """)
        module = self.root / "choice.rs"
        extra = self.root / "extra.inc"
        module.write_text("pub const C: char = 'a';")
        extra.write_text("'c'")
        self.env.pop("MIR_TEST_SET", None)
        spy, log = self.observe_compiler("-Zcodegen-backend=*")

        cold = self.checked_mir("aceg", False, "--no-jit")
        self.assertEqual(cold["result"]["native_calls"], 0)
        self.assertEqual(log.read_bytes(), b"build\n")
        warm = self.checked_mir("aceg", True, "--threshold=1")
        self.assertEqual(warm["native_return"]["entry"], 2)
        self.assertEqual(log.read_bytes(), b"build\n")
        fresh = self.predicate("check")
        self.assertEqual(fresh.returncode, 0, fresh.stderr)
        self.assertEqual(log.read_bytes(), b"build\n" * 2)

        for path, old, new, letters in [(module, "'a'", "'b'", "bceg"), (extra, "'c'", "'d'", "bdeg")]:
            self.edit_preserving_mtime(path, old, new)
            self.checked_mir(letters, False)
        self.env["MIR_TEST_SET"] = ""
        self.checked_mir("bdfg", False)
        self.env["RUSTFLAGS"] = "--cfg=changed"
        self.checked_mir("bdfh", False)
        self.checked_mir("bdfh", True)
        spy.write_text(spy.read_text() + "# replacement compiler\n")
        self.checked_mir("bdfh", False)
        self.checked_mir("o", False, root="other")
        self.assertEqual(log.read_bytes(), b"build\n" * 8)

    def test_mir_cache_rejects_stale_and_unchecked_graphs(self):
        src = "mod choice; pub fn check(c: char) -> bool { c == 'x' }"
        lib = self.library(src)
        (self.root / "choice.rs").touch()
        self.checked_mir("x", False)
        self.checked_mir("x", True)
        entry, = (self.root / "mir").glob("*.zmc")
        valid = entry.read_bytes()
        for damage in (valid[:8], valid[:-1] + bytes([valid[-1] ^ 1])):
            entry.write_bytes(damage)
            self.checked_mir("x", False)
            self.checked_mir("x", True)

        def reject(reason, *flags):
            before = {path: path.read_bytes() for path in entry.parent.glob("*.zmc")}
            run = self.predicate("check", "--mir-cache=mir", *flags)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(reason, run.stderr)
            self.assertFalse(run.stdout)
            self.assertNotIn("prepared", dict(events(run.stderr.decode())))
            self.assertTrue(before == {path: path.read_bytes() for path in entry.parent.glob("*.zmc")})

        reject(b"not reachable", "--native=core-char")
        # A new, ambiguous module file is absent from the previous dep-info.
        ambiguous = self.root / "choice/mod.rs"
        ambiguous.parent.mkdir()
        ambiguous.touch()
        reject(b"E0761")
        ambiguous.unlink()
        lib.write_text(src + "fn broken(){let mut x=0;let a=&x;x=2;let _b=*a;}")
        reject(b"E0506")
        lib.write_text("pub fn check(c: char) -> bool { c as u32 == 4 }")
        reject(b"UnsupportedLocalType")

    def transitive_library(self, body="leaf::accept(c)", *, consumers=(), direct=True, adapters="adapters"):
        self.library("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }",
                     f"pub fn is_rust_whitespace(c: char) -> bool {{ {body} }}",
                     "pub fn accept(c: char) -> bool { c == 'x' }", consumers=consumers, direct=direct)
        return ["--native=parser::is_rust_whitespace", f"--adapter-cache={adapters}"]

    def test_mir_cache_rechecks_transitive_dependencies(self):
        flags = self.transitive_library()
        for letter in "xy":
            if letter == "y":
                self.edit_preserving_mtime(self.root / "parser/leaf/lib.rs", "'x'", "'y'")
            for hit in (False, True):
                trace = self.checked_mir(letter, hit, *flags)
                self.assertEqual(trace["native_bound"]["cache_hit"], int(hit))
                self.assertEqual(trace["result"]["dependency_calls"], 0x110000 - 0x800)
        (self.root / "parser/lib.rs").write_text(
            "#[track_caller] pub fn is_rust_whitespace(_: char) -> bool { true }")
        run = self.predicate("check", "--mir-cache=mir", *flags)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"safe non-generic Rust fn(char) -> bool", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))

    def test_mir_cache_binds_the_requested_root(self):
        self.library("pub fn check(c: char) -> bool { c == 'q' } pub fn other(c: char) -> bool { c == 'x' }")
        self.checked_mir("q", False)
        entry, = (self.root / "mir").glob("*.zmc")
        self.checked_mir("x", False, root="other")
        other, = set(entry.parent.glob("*.zmc")) - {entry}
        entry.write_bytes(other.read_bytes())
        self.checked_mir("q", False)
        self.checked_mir("q", True)

        # A build script can overwrite the requested function in rustc's environment.
        (self.root / "build.rs").write_text('fn main() { println!("cargo::rustc-env=ZRUST_MIR_ROOT=probe::other"); }')
        run = self.predicate("check", "--mir-cache=mir")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"ChangedMirRequest", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))

    def test_mir_cache_bypasses_proc_macros(self):
        # This file read has no dependency record for the runner to recheck.
        self.library("pub fn check(c: char) -> bool { c == parser::value!() }", parser="""
            extern crate proc_macro;
            #[proc_macro]
            pub fn value(_: proc_macro::TokenStream) -> proc_macro::TokenStream {
                std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/value"))
                    .unwrap().parse().unwrap()
            }
        """)
        manifest = self.root / "parser/Cargo.toml"
        manifest.write_text(manifest.read_text() + "proc-macro = true\n")
        for extra in ([], ["--warm"]):
            for letter in "ab":
                (manifest.parent / "value").write_text(repr(letter))
                trace = self.checked_mir(letter, False, *extra, cacheable=False)
                if extra:
                    self.check_warm_path(trace, False, cacheable=False)
        self.assertFalse(list((self.root / "mir").glob("*.zm[wc]")))

    def observe_tools(self):
        # Keep both tools and log outside the workspace. A log write must never
        # turn a potential hit into a source edit.
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        tools = Path(scratch.name) / "bin"
        tools.mkdir()
        log = tools.parent / "invocations"
        for name in ("rustup", "cargo", "rustc", "xcrun"):
            real = RUSTC if name == "rustc" else shutil.which(name, path=self.env["PATH"])
            self.assertTrue(real, name)
            proxy = tools / name
            proxy.write_text(f'#!/bin/sh\nset -eu\necho "{name} $*" >> {shlex.quote(str(log))}\n'
                             f'exec {shlex.quote(str(real))} "$@"\n')
            proxy.chmod(0o700)
        self.env["ZRUST_RUSTC"] = str(tools / "rustc")
        self.env["PATH"] = str(tools) + os.pathsep + self.env["PATH"]
        return log

    def check_warm_path(self, trace, hit, cacheable=True, *, rechecked=False, dependency=False):
        front = trace["frontend_done"]
        self.assertEqual((front["warm_hit"], front["warm_stored"], front["cargo_runs"]),
                         (int(hit), int(cacheable and not hit), int(not (hit or rechecked))), front)
        self.assertGreaterEqual(front["warm_lookup_ns"], 0)
        self.assertGreaterEqual(front["warm_store_ns"], 0)
        if hit:
            # Child RSS also covers tools called by absolute path, such as /usr/bin/xcrun.
            self.assertEqual(front["rustc_rss"], 0)
            self.assertEqual(front["warm_store_ns"], 0)
            self.assertEqual(trace["result"]["children_rss"], 0)
        if (hit or rechecked) and "native_bound" in trace:
            bound = trace["native_bound"]
            self.assertEqual((bound["cache_hit"], bound["cache_stored"]), (int(not dependency), int(dependency)))
            if dependency:
                self.assertGreater(bound["build_ns"], 0)
            else:
                self.assertEqual(bound["build_ns"], 0)

    def check_direct_rustc(self, tools):
        # A compiler query, Cargo scheduling or adapter rebuild would add another invocation.
        self.assertEqual(len(tools.splitlines()), 1, tools)
        self.assertTrue(tools.startswith("rustc "), tools)
        self.assertIn("-Zcodegen-backend=", tools)
        self.assertIn("-Clinker=/dev/null", tools)

    def check_dependency_tools(self, tools, count, *, transitive=False, consumers=()):
        commands = tools.splitlines()
        crates = (["leaf"] if transitive else []) + sorted(consumers) + ["parser", "probe", "zrust_mir_adapter"]
        # Only the adapter links a dylib. Its linker may request the SDK.
        if count == len(crates) and commands and commands[-1] == "xcrun --sdk macosx --show-sdk-path":
            commands.pop()
        self.assertEqual(len(commands), count, tools)
        observed = []
        for line in commands:
            match = re.match(r"^rustc .*--crate-name[ =](\w+)\b", line)
            self.assertIsNotNone(match, line)
            crate = match[1]
            observed.append(crate)
            if crate in ("parser", "leaf", *consumers):
                self.assertNotIn("-Zcodegen-backend=", line)
            deps = []
            if crate == "probe":
                self.check_direct_rustc(line)
                deps = ["parser"]
            elif crate == "zrust_mir_adapter":
                self.assertIn("--extern=parser=", line)
            elif crate in consumers:
                deps = ["leaf"]
            elif crate == "parser" and transitive:
                deps = list(consumers)
                if not consumers or "leaf=" in line:
                    deps.append("leaf")
            for dep in deps:
                self.assertRegex(line, rf"--extern[ =]{dep}=\S+\.rmeta\b")
                self.assertNotRegex(line, rf"--extern[ =]{dep}=\S*/target/")
        # Independent consumers can run in either order, after leaf and before parser.
        observed[1:1 + len(consumers)] = sorted(observed[1:1 + len(consumers)])
        self.assertEqual(observed, crates[:count], tools)

    def warm_launch(self, log, letters, hit, *flags, mir_hit=False, root="check", rechecked=False,
                    dependency=False, transitive=False, consumers=(), warm_cacheable=True):
        log.write_text("")
        trace = self.checked_mir(letters, hit or mir_hit, "--warm", *flags, root=root)
        transitive = transitive or bool(consumers)
        dependency = dependency or transitive
        rechecked = rechecked or dependency
        self.check_warm_path(trace, hit, cacheable=warm_cacheable, rechecked=rechecked, dependency=dependency)
        front = trace["frontend_done"]
        if "--recheck-deps" in flags:
            self.assertEqual(front["dep_analyses"], int(dependency) + int(transitive) + len(consumers), front)
            if dependency:
                self.assertGreater(front["dep_recheck_ns"], 0, front)
            else:
                self.assertEqual(front["dep_recheck_ns"], 0, front)
        if any(flag.startswith("--recheck-transitive=") for flag in flags):
            if transitive:
                self.assertGreater(front["transitive_recheck_ns"], 0, front)
                self.assertLess(front["transitive_recheck_ns"], front["dep_recheck_ns"], front)
            else:
                self.assertEqual(front["transitive_recheck_ns"], 0, front)
        if "--recheck-shared" in flags:
            if consumers:
                self.assertGreater(front["consumer_recheck_ns"], 0, front)
                self.assertLess(front["consumer_recheck_ns"] + front["transitive_recheck_ns"],
                                front["dep_recheck_ns"], front)
            else:
                self.assertEqual(front["consumer_recheck_ns"], 0, front)
        if "--recheck" in flags:
            self.assertEqual(front["rechecked"], int(rechecked), front)
            if rechecked:
                self.assertGreater(front["recheck_ns"], 0, front)
                self.assertGreater(front["rustc_rss"], 0, front)
            else:
                self.assertEqual(front["recheck_ns"], 0, front)
        tools = log.read_text()
        if hit:
            self.assertEqual(tools, "")
        elif dependency:
            self.check_dependency_tools(tools, 3 + int(transitive) + len(consumers),
                                        transitive=transitive, consumers=consumers)
        elif rechecked:
            self.check_direct_rustc(tools)
        else:
            self.assertIn("rustup run ", tools)
            self.assertIn(" cargo rustc ", tools)
            self.assertIn("rustc --target=", tools)
        return trace

    def test_resident_reloads_queries_and_rejects_borrow_error(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            pid = None
            for letter, count, hit in [("a", 1, False), ("b", 2, False), ("b", 2, True), ("a", 3, False)]:
                if count > 1 and not hit:
                    self.edit_preserving_mtime(lib, "'a'" if letter == "b" else "'b'", repr(letter))
                _, table, trace = request()
                worker, front = trace["resident"], trace["frontend_done"]
                pid = pid or worker["pid"]
                self.assertEqual((worker["pid"], worker["analyses"], worker["incremental_loaded"]),
                                 (pid, count, int(count > 1 and not hit)))
                self.assertEqual((front["cargo_runs"], front["warm_hit"], front["rechecked"]),
                                 (int(count == 1), int(hit), int(not hit)))
                self.assertEqual(worker["graph_overlap_ns"] > 0, count > 1 and not hit)
                self.assertEqual(worker["export_reused"], int(count == 3))
                if worker["export_reused"]:
                    self.assertEqual(front["export_ns"], 0)
                self.assertEqual((table.count(1), table[ord(letter)]), (1, 1))
            before = mir_resident.snapshot(cache)
            lib.write_text(lib.read_text() + "fn broken(){let mut x=0;let a=&x;x=2;let _b=*a;}")
            request(reject="E0506")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_fresh_leaf_exports_and_fallback(self):
        helper = "fn helper(c: char) -> bool { c == 'h' }\n"
        decl = "pub fn check(c: char) -> bool "
        lib = self.library(helper + decl + "{ matches!(c, 'a' | 'b') }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            for letter in "cd":
                lib.write_text(helper + decl + "{ matches!(c, 'a' | 'b' | '" + letter + "') }")
                _, table, trace = request()
                self.assertEqual((table.count(1), table[ord(letter)]), (3, 1))
                self.assertEqual(trace["resident"]["checked_leaf"], 1)
                self.assertEqual(trace["resident"]["export_reused"], 0)
                self.assertGreater(trace["frontend_done"]["export_ns"], 0)
            # A different declaration, a new edge and a second changed owner
            # must each use the full path, even after a successful leaf edit.
            for text, letter in [
                (helper + "#[allow(dead_code)] " + decl + "{ c == 'i' }", "i"),
                (helper + decl + "{ helper(c) }", "h"),
                (helper.replace("'h'", "'z'") + decl + "{ c == 'j' }", "j"),
            ]:
                lib.write_text(text)
                _, table, trace = request()
                self.assertEqual((table.count(1), table[ord(letter)]), (1, 1))
                self.assertEqual(trace["resident"]["checked_leaf"], 0)
                self.assertEqual(trace["resident"]["export_reused"], 0)
                self.assertEqual(trace["frontend_done"]["cargo_runs"], 0)
            before = mir_resident.snapshot(cache)
            lib.write_text(helper + decl + "{ unsafe { c == 'x' } }")
            request(reject="unsafe block in selected library code")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_leaf_requires_fresh_dep_info(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            before = mir_resident.snapshot(cache)
            # This read can disappear from optimized MIR. It must still
            # appear in dep-info and prevent publication of the new body.
            lib.write_text("""pub fn check(c: char) -> bool { let _ = env!("PATH"); c == 'b' }""")
            request(reject="ChangedInputs")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_rejects_failing_instantiation(self):
        source = "fn generic<const N: usize>() { const { assert!(N > 0) } }\n"
        lib = self.library(source + "pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            before = mir_resident.snapshot(cache)
            lib.write_text(source + "pub fn check(c: char) -> bool { generic::<0>(); c == 'b' }")
            request(reject="E0080")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_reuses_watches_only_for_undisturbed_inputs(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        with tempfile.TemporaryDirectory() as outside:
            cache = Path(outside) / "mir"
            with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
                request()
                for old, new, reuse in [("a", "b", 0), ("b", "c", 1), ("c", "d", 0)]:
                    if new == "d":
                        # An editor's atomic replacement invalidates the directory watch.
                        copy = lib.with_suffix(".new")
                        copy.write_bytes(lib.read_bytes())
                        copy.replace(lib)
                    self.edit_preserving_mtime(lib, repr(old), repr(new))
                    _, table, trace = request()
                    self.assertEqual(table[ord(new)], 1)
                    self.assertEqual(trace["resident"]["watches_reused"], reuse)
                    self.assertEqual(trace["resident"]["graph_confirmed"], 1)
                    self.assertEqual(trace["resident"]["export_reused"], 0)

    def test_resident_rejects_late_unused_feature_lint(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            before = mir_resident.snapshot(cache)
            # rustc reports this lint after the backend has emitted MIR.
            lib.write_text("#![deny(unused_features)]\n#![feature(test)]\n" + lib.read_text())
            request(reject="declared but not used")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_rejects_changed_artifact_with_restored_mtime(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }",
                           "pub fn unused() {}")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            archive, = (self.root / "target/zrust-mir").rglob("libparser-*.rlib")
            original = archive.stat()
            # Ensure both checks can memoize the original digest.
            time.sleep(max(0, original.st_ctime + 2.1 - time.time()))
            request()
            _, _, trace = request()
            self.assertGreater(trace["resident"]["digest_hits"], 0)
            before = mir_resident.snapshot(cache)
            data = archive.read_bytes()
            archive.write_bytes(bytes([data[0] ^ 1]) + data[1:])
            os.utime(archive, ns=(original.st_atime_ns, original.st_mtime_ns))
            self.edit_preserving_mtime(lib, "'a'", "'b'")
            # Depending on Cargo's layout the archive is in the library
            # search set or covered only by the project artifact check.
            request(reject=("ChangedInputs", "ChangedProject"))
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_requires_the_previous_query_graph(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            _, _, trace = request()
            # Look only at this runner's compiler. A lost graph must fail the
            # assertion inside rustc even if a full analysis would succeed.
            pid = trace["resident"]["pid"]
            command = self.invoke("/bin/ps", "-ww", "-p", str(pid), "-o", "command=").stdout
            self.assertTrue(command.startswith(str(RUNNER.with_name("zrust-mir-rustc")) + " "), command)
            match = re.search(r" -Cincremental=(/private/tmp/zrust-recheck-[a-f0-9]{32}/incremental)$", command)
            self.assertIsNotNone(match, command)
            scratch = Path(match[1])
            graph, = scratch.rglob("dep-graph.bin")
            initial = graph.stat()
            files = set(scratch.rglob("*"))
            self.edit_preserving_mtime(lib, "'a'", "'b'")
            _, answers, trace = request()
            self.assertEqual(answers[ord("b")], 1)
            self.assertEqual(trace["resident"]["incremental_loaded"], 1)
            self.assertEqual(set(scratch.rglob("*")), files)
            self.assertTrue(os.path.samestat(initial, graph.stat()))
            self.assertEqual(initial.st_mtime_ns, graph.stat().st_mtime_ns)
            graph.rename(graph.with_suffix(".missing"))
            # Even an exact undo must reload the graph and pass analysis.
            self.edit_preserving_mtime(lib, "'b'", "'a'")
            before = mir_resident.snapshot(cache)
            request(reject="existing incremental cache directory")
            self.assertEqual(mir_resident.snapshot(cache), before)
        self.assertFalse(scratch.parent.exists())

    def test_resident_rejects_new_input_after_successful_analysis(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
            request()
            before = mir_resident.snapshot(cache)
            lib.write_text(lib.read_text() + 'pub const NEW: Option<&str> = option_env!("MIR_NEW");')
            request(reject="ChangedInputs")
            self.assertEqual(mir_resident.snapshot(cache), before)

    def test_resident_stops_on_changed_graph_or_receipt(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        cache = self.root / "mir"
        for damage in ("manifest", "receipt"):
            with mir_resident.session(self.root, self.env, cache, "probe", "check") as request:
                request()
                if damage == "manifest":
                    with (self.root / "Cargo.toml").open("a") as manifest:
                        manifest.write("# changed\n")
                    self.edit_preserving_mtime(lib, "'a'", "'b'")
                    reason = "ChangedProject"
                else:
                    index, = cache.glob("*.zmw")
                    index.write_bytes(index.read_bytes()[:-1])
                    reason = "MissingResidentEvidence"
                before = mir_resident.snapshot(cache)
                request(reject=reason)
                self.assertEqual(mir_resident.snapshot(cache), before)

    def test_warm_rechecks_project_configuration_and_toolchain(self):
        lib = self.library("""
            const ENV: char = if option_env!("MIR_WARM_SET").is_some() { 'd' } else { 'c' };
            const FEATURE: char = if cfg!(feature = "flip") { 'f' } else { 'e' };
            pub fn check(c: char) -> bool { c == 'a' || c == ENV || c == FEATURE }
            pub fn other(c: char) -> bool { c == 'o' }
        """)
        manifest = self.root / "Cargo.toml"
        manifest.write_text(manifest.read_text() + "[features]\nflip=[]\n")
        self.env.pop("MIR_WARM_SET", None)
        log = self.observe_tools()
        self.warm_launch(log, "ace", False, "--no-jit")
        warm = self.warm_launch(log, "ace", True, "--threshold=1")
        self.assertEqual(warm["native_return"]["entry"], 2)
        self.checked_mir("ace", True)
        self.assertIn(" cargo rustc ", log.read_text())
        self.edit_preserving_mtime(lib, "'a'", "'b'")
        self.warm_launch(log, "bce", False)
        self.env["MIR_WARM_SET"] = ""
        self.warm_launch(log, "bde", False)
        manifest.write_text(manifest.read_text() + 'default=["flip"]\n')
        self.warm_launch(log, "bdf", False)
        self.warm_launch(log, "bdf", True)
        proxy = Path(self.env["ZRUST_RUSTC"])
        proxy.write_text(proxy.read_text() + "# replacement compiler\n")
        self.warm_launch(log, "bdf", False)
        self.warm_launch(log, "o", False, root="other")
        self.warm_launch(log, "o", True, root="other")
        lib.write_text(lib.read_text() + "fn broken(){let mut x=0;let a=&x;x=2;let _b=*a;}")
        run = self.predicate("other", "--mir-cache=mir", "--warm")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"E0506", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))

    def test_warm_skips_index_when_adapter_publication_fails(self):
        log = self.observe_tools()
        # Keep the blocker outside the project so workspace discovery cannot cause the miss.
        adapters = log.parent / "adapters"
        flags = self.transitive_library(adapters=adapters)
        self.warm_launch(log, "x", False, *flags)
        index, = (self.root / "mir").glob("*.zmw")
        original = index.stat()
        blocked = self.block_adapter_store(adapters)

        for existing in (True, False):
            trace = self.warm_launch(log, "x", False, *flags, mir_hit=True, warm_cacheable=False)
            bound = trace["native_bound"]
            self.assertEqual((bound["cache_hit"], bound["cache_stored"]), (0, 0))
            self.assertGreater(bound["build_ns"], 0)
            if existing:
                self.assertTrue(os.path.samestat(original, index.stat()))
                index.unlink()
            else:
                self.assertFalse(list(index.parent.glob("*.zmw")))

        shutil.rmtree(blocked)
        recovered = self.warm_launch(log, "x", False, *flags, mir_hit=True)
        self.assertEqual(recovered["native_bound"]["cache_stored"], 1)
        self.warm_launch(log, "x", True, *flags)

    def damage_entry(self, directory, ext, previous=()):
        entry, = set((self.root / directory).glob(f"*.{ext}")).difference(previous)
        self.damage_file(entry)

    @staticmethod
    def damage_file(entry):
        payload = entry.read_bytes()
        entry.write_bytes(payload[:-1] + bytes([payload[-1] ^ 1]))

    def test_warm_rechecks_native_inputs_and_all_three_entries(self):
        flags = self.transitive_library()
        log = self.observe_tools()
        self.warm_launch(log, "x", False, *flags)
        self.warm_launch(log, "x", True, *flags)
        for directory, ext in [("mir", "zmw"), ("mir", "zmc"), ("adapters", "zma")]:
            with self.subTest(damaged=ext):
                self.damage_entry(directory, ext)
                trace = self.warm_launch(log, "x", False, *flags, mir_hit=ext != "zmc")
                self.assertEqual(trace["native_bound"]["cache_hit"], int(ext != "zma"))
                self.warm_launch(log, "x", True, *flags)
        self.edit_preserving_mtime(self.root / "parser/leaf/lib.rs", "'x'", "'y'")
        self.warm_launch(log, "y", False, *flags)
        trace = self.warm_launch(log, "y", True, *flags)
        self.assertEqual(trace["result"]["dependency_calls"], 0x110000 - 0x800)

    def test_warm_rechecks_cargo_discovery(self):
        self.library("""
            #![allow(unexpected_cfgs)]
            pub fn check(c: char) -> bool { c == if cfg!(flip) { 'f' } else { 'a' } }
        """)
        log = self.observe_tools()
        self.warm_launch(log, "a", False)
        self.warm_launch(log, "a", True)
        config = self.root / ".cargo/config.toml"
        config.parent.mkdir()
        config.write_text('[build]\nrustflags = ["--cfg=flip"]\n')
        self.warm_launch(log, "f", False)
        self.warm_launch(log, "f", True)
        self.edit_preserving_mtime(config, "flip", "flop")
        self.warm_launch(log, "a", False)
        self.warm_launch(log, "a", True)
        # Cargo must see a broken lockfile before any graph can execute.
        (self.root / "Cargo.lock").write_text("version = [")
        log.write_text("")
        run = self.predicate("check", "--mir-cache=mir", "--warm")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(" cargo rustc ", log.read_text())
        self.assertFalse(run.stdout or events(run.stderr.decode()))

    def test_warm_bypasses_inputs_changed_during_analysis(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 's' }")
        search = self.root / "extra"
        search.mkdir()
        self.env["RUSTFLAGS"] = f"-L dependency={search}"
        spy, _ = self.observe_compiler("-Zcodegen-backend=*")
        original = spy.read_text()
        # A successful compiler exit alone cannot authorize publication.
        # Even a late archive outside the explicit --extern list matters.
        archive = search / "liblate.rlib"
        for path in (lib, archive):
            spy.write_text(original.replace("echo build", f"touch {shlex.quote(str(path))}; echo build"))
            trace = self.checked_mir("s", False, "--warm", cacheable=False)
            self.check_warm_path(trace, False, cacheable=False)
            self.assertFalse(list((self.root / "mir").glob("*.zm[wc]")))
        self.assertTrue(archive.exists())
        spy.write_text(original)
        self.check_warm_path(self.checked_mir("s", False, "--warm"), False)
        self.check_warm_path(self.checked_mir("s", True, "--warm"), True)
        archive.unlink()
        self.check_warm_path(self.checked_mir("s", False, "--warm"), False)

    def test_warm_bypasses_workspace_build_scripts(self):
        self.library("pub fn check(c: char) -> bool { c == 's' }")
        (self.root / "build.rs").write_text('fn main(){println!("cargo::rerun-if-changed=build.rs");}')
        for hit in (False, True):
            trace = self.checked_mir("s", hit, "--warm")
            self.check_warm_path(trace, False, cacheable=False)
        self.assertFalse(list((self.root / "mir").glob("*.zmw")))

    def cargo_files(self):
        return {p: p.stat().st_mtime_ns for p in (self.root / "target").rglob("*") if p.is_file()}

    def test_recheck_module_edit_runs_rustc_and_promotes_again(self):
        self.library("mod choice; pub fn check(c: char) -> bool { choice::accept(c) }")
        module = self.root / "choice.rs"
        module.write_text("pub fn accept(c: char) -> bool { c == 'a' }")
        log = self.observe_tools()
        self.warm_launch(log, "a", False, "--recheck")
        self.warm_launch(log, "a", True, "--recheck")

        before = self.cargo_files()
        self.assertTrue(before)
        for old, new in [("a", "b"), ("b", "c")]:
            self.edit_preserving_mtime(module, repr(old), repr(new))
            for hit in (False, True):
                trace = self.warm_launch(log, new, hit, "--recheck", "--threshold=1", rechecked=not hit)
                self.assertEqual(trace["native_return"]["entry"], 2)
                self.assertEqual(trace["result"]["native_calls"], 0x110000 - 0x800 - 1)
                self.assertEqual(self.cargo_files(), before)

    def mutate_after_root_analysis(self, log, path, action="echo >>"):
        # Enable the race after seeding the cache, without changing the recorded compiler.
        marker = log.parent / "mutate"
        proxy = Path(self.env["ZRUST_RUSTC"])
        proxy.write_text(proxy.read_text().replace("exec ", "") +
                         f'if test -f {shlex.quote(str(marker))}; then\n'
                         f'  case "$*" in *-Zcodegen-backend=*) {action} {shlex.quote(str(path))};; esac\nfi\n')
        return marker

    def test_recheck_keeps_last_good_entry_on_error(self):
        source = "pub fn check(c: char) -> bool { c == 'a' }"
        lib = self.library(source)
        log = self.observe_tools()
        marker = self.mutate_after_root_analysis(log, lib)
        self.warm_launch(log, "a", False, "--recheck")

        def entries():
            return {p: p.read_bytes() for p in (self.root / "mir").iterdir()}

        before = entries()
        for body, reason in [
            ("c", b"E0308"),
            ("let mut x=c; let r=&x; x='b'; *r == c", b"E0506"),
            ("c as u32 == 4", b"UnsupportedLocalType"),
            ("c == 'z'", b"ChangedInputs"),
        ]:
            with self.subTest(reason=reason):
                if reason == b"ChangedInputs":
                    marker.touch()
                lib.write_text(source.replace("c == 'a'", body))
                log.write_text("")
                run = self.predicate("check", "--mir-cache=mir", "--warm", "--recheck")
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(reason, run.stderr)
                self.assertFalse(run.stdout or events(run.stderr.decode()))
                self.check_direct_rustc(log.read_text())
                self.assertTrue(entries() == before)
        lib.write_text(source)
        self.warm_launch(log, "a", True, "--recheck")

    def test_recheck_reuses_adapter_only_with_verified_dependencies(self):
        flags = ["--recheck", *self.transitive_library()]
        lib = self.root / "lib.rs"
        lib.write_text("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) || c == 'a' }")
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.edit_preserving_mtime(lib, "'a'", "'b'")
        edit = self.warm_launch(log, "xb", False, *flags, rechecked=True)
        self.assertEqual(edit["result"]["dependency_calls"], 0x110000 - 0x800)
        self.warm_launch(log, "xb", True, *flags)
        # A simultaneous root edit must not mask missing evidence for any layer.
        old = "b"
        for directory, ext, new in [("mir", "zmw", "c"), ("mir", "zmc", "d"), ("adapters", "zma", "e")]:
            with self.subTest(damaged=ext):
                self.damage_entry(directory, ext)
                self.edit_preserving_mtime(lib, repr(old), repr(new))
                trace = self.warm_launch(log, "x" + new, False, *flags)
                self.assertEqual(trace["native_bound"]["cache_hit"], int(ext != "zma"))
                old = new
        self.edit_preserving_mtime(self.root / "parser/leaf/lib.rs", "'x'", "'y'")
        self.edit_preserving_mtime(lib, "'e'", "'f'")
        changed = self.warm_launch(log, "yf", False, *flags)
        self.assertEqual(changed["native_bound"]["cache_hit"], 0)
        self.warm_launch(log, "yf", True, *flags)

    def test_recheck_requires_dependency_source_evidence(self):
        flags = ["--recheck", *self.transitive_library()]
        log = self.observe_tools()
        self.warm_launch(log, "x", False, *flags)
        # The rlib can remain intact when the checksums for its sources disappear.
        dep_info, = (self.root / "target").rglob("leaf-*.d")
        dep_info.unlink()
        (self.root / "lib.rs").write_text(
            "pub fn check(c: char) -> bool { c == 'y' || parser::is_rust_whitespace(c) }")
        log.write_text("")
        trace = self.checked_mir("xy", False, "--warm", *flags)
        self.assertIn(" cargo rustc ", log.read_text())
        self.assertEqual(trace["frontend_done"]["rechecked"], 0)

    def test_recheck_rejects_other_changes_alongside_source_edits(self):
        lib = self.library("""
            #![allow(unexpected_cfgs)]
            const EXTRA: char = include!("extra.inc");
            const CFG: char = if cfg!(flip) { 'f' } else { 'g' };
            const FEATURE: char = if cfg!(feature = "enable") { 'h' } else { 'i' };
            pub fn check(c: char) -> bool { c == 'a' || c == EXTRA || c == CFG || c == FEATURE }
        """)
        extra = self.root / "extra.inc"
        extra.write_text("'x'")
        manifest = self.root / "Cargo.toml"
        manifest.write_text(manifest.read_text() + "[features]\nenable=[]\n")
        log = self.observe_tools()
        self.warm_launch(log, "axgi", False, "--recheck")
        self.edit_preserving_mtime(extra, "'x'", "'y'")
        self.edit_preserving_mtime(lib, "'a'", "'b'")
        self.warm_launch(log, "bygi", False, "--recheck")
        config = self.root / ".cargo/config.toml"
        config.parent.mkdir()
        config.write_text('[build]\nrustflags = ["--cfg=flip"]\n')
        self.edit_preserving_mtime(lib, "'b'", "'c'")
        self.warm_launch(log, "cyfi", False, "--recheck")
        manifest.write_text(manifest.read_text() + 'default=["enable"]\n')
        self.edit_preserving_mtime(lib, "'c'", "'d'")
        self.warm_launch(log, "dyfh", False, "--recheck")
        secret = "private-recheck-test-value"
        self.env["MIR_RECHECK_SECRET"] = secret
        self.edit_preserving_mtime(lib, "'d'", "'e'")
        self.warm_launch(log, "eyfh", False, "--recheck")
        self.warm_launch(log, "eyfh", True, "--recheck")
        for p in (self.root / "mir").iterdir():
            self.assertFalse(secret.encode() in p.read_bytes(), p)

    def test_recheck_bypasses_unexpected_compiler_sysroot(self):
        self.library("pub fn check(c: char) -> bool { c == 'a' }")
        log = self.observe_tools()
        proxy = Path(self.env["ZRUST_RUSTC"])
        other = log.parent / "other-toolchain"
        other.symlink_to(Path(RUSTC).parent.parent, target_is_directory=True)
        # Model a proxy resolving a different sysroot outside rustup run.
        query = ('if test "$#" = 4 && test "$2" = "--print=sysroot"; then\n'
                 f'  echo {shlex.quote(str(other))}\n  {shlex.quote(RUSTC)} "$@" | tail -n +2\n  exit 0\nfi\n')
        proxy.write_text(proxy.read_text().replace("exec ", query + "exec "))
        trace = self.checked_mir("a", False, "--warm", "--recheck")
        self.check_warm_path(trace, False, cacheable=False)
        self.assertFalse(list((self.root / "mir").glob("*.zmw")))

    def test_recheck_new_cargo_env_read_never_uses_the_parent_value(self):
        lib = self.library("pub fn check(c: char) -> bool { c == 'a' }")
        log = self.observe_tools()
        self.warm_launch(log, "a", False, "--recheck")
        lib.write_text("""
            const EXPECTED: char = match option_env!("CARGO_PKG_NAME") {
                Some(name) if name.as_bytes()[0] == b'p' => 'x',
                _ => 'y',
            };
            pub fn check(c: char) -> bool { c == EXPECTED }
        """)
        log.write_text("")
        run = self.predicate("check", "--mir-cache=mir", "--warm", "--recheck")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"ChangedInputs", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))
        self.check_direct_rustc(log.read_text())

    def dependency_workspace(self, *, consumers=(), direct=True):
        deps = (["leaf"] if direct else []) + list(consumers)
        call = " && ".join(f"{name}::accept(c)" for name in deps)
        flags = self.transitive_library(f"{call} || c == 'a'", consumers=consumers, direct=direct)
        # Cargo must send the commands through the workspace wrapper.
        manifest = self.root / "Cargo.toml"
        # Cargo also enrolls each local path dependency inside the workspace.
        manifest.write_text(manifest.read_text() + '[workspace]\nmembers=["parser"]\n')
        return self.root / "parser/lib.rs", ["--recheck", "--recheck-deps", *flags]

    def transitive_workspace(self, selected="leaf", *, consumers=(), direct=True):
        parser, flags = self.dependency_workspace(consumers=consumers, direct=direct)
        return parser, parser.parent / "leaf/lib.rs", [*flags, f"--recheck-transitive={selected}"]

    def shared_workspace(self, consumers=("bridge",), *, direct=True):
        parser, leaf, flags = self.transitive_workspace(consumers=consumers, direct=direct)
        return parser, leaf, [*flags, "--recheck-shared"]

    def test_recheck_deps_invalidates_caller_and_adapter(self):
        parser, flags = self.dependency_workspace()
        marker = parser.with_name("marker.rs")
        marker.write_text("pub const fn letter() -> char { 'a' }")
        parser.write_text("mod marker; pub use marker::letter;\n" + parser.read_text().replace("'a'", "letter()"))
        self.check_dependency_invalidation(marker, flags)

    def test_recheck_transitive_invalidates_parser_caller_and_adapter(self):
        parser, leaf, flags = self.transitive_workspace()
        # A stale leaf archive or either stale folded constant would suppress
        # the new answer. Keep the cross-crate call observable at link time.
        leaf.write_text("""
            pub const fn letter() -> char { 'a' }
            #[inline(never)] pub fn accept(c: char) -> bool { c == letter() }
        """)
        parser.write_text("""
            const EXPECTED: char = leaf::letter();
            pub const fn letter() -> char { EXPECTED }
            pub fn is_rust_whitespace(c: char) -> bool { leaf::accept(c) && c == EXPECTED }
        """)
        self.check_dependency_invalidation(leaf, flags, transitive=True)

    def test_recheck_shared_refreshes_both_branches_caller_and_adapter(self):
        consumers = ("bridge", "peer")
        parser, leaf, flags = self.shared_workspace(consumers, direct=False)
        # No direct parser -> leaf edge. Either stale folded constant or a
        # stale native implementation on either branch suppresses the answer.
        leaf.write_text("""
            pub const fn letter() -> char { 'a' }
            #[inline(never)] pub fn accept(c: char) -> bool { c == letter() }
        """)
        for name in consumers:
            (parser.parent / name / "lib.rs").write_text("""
                const EXPECTED: char = leaf::letter();
                pub const fn letter() -> char { EXPECTED }
                #[inline(never)] pub fn accept(c: char) -> bool { c == EXPECTED && leaf::accept(c) }
            """)
        parser.write_text("""
            pub const fn letter() -> char { bridge::letter() }
            pub fn is_rust_whitespace(c: char) -> bool {
                c == peer::letter() && bridge::accept(c) && peer::accept(c)
            }
        """)
        self.check_dependency_invalidation(leaf, flags, consumers=consumers)

    def check_dependency_invalidation(self, marker, flags, *, transitive=False, consumers=()):
        transitive = transitive or bool(consumers)
        lib = self.root / "lib.rs"
        lib.write_text("""
            const MARKER: char = parser::letter();
            pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) && c == MARKER }
        """)
        log = self.observe_tools()
        self.warm_launch(log, "a", False, *flags)
        self.warm_launch(log, "a", True, *flags)
        before = self.cargo_files()
        self.assertTrue(before)
        for generation, (old, new) in enumerate([("a", "b"), ("b", "c")], start=2):
            self.edit_preserving_mtime(marker, repr(old), repr(new))
            edit = self.warm_launch(log, new, False, *flags, dependency=True,
                                    transitive=transitive, consumers=consumers)
            self.assertEqual(edit["result"]["parser_calls"], 0x110000 - 0x800)
            self.warm_launch(log, new, True, *flags)
            for pattern in ("mir/*.zmc", "adapters/*.zma"):
                self.assertEqual(len(list(self.root.glob(pattern))), generation, pattern)
            rebuilt = 1 + int(transitive) + len(consumers)
            self.assertEqual(len(list(self.root.glob("mir/*.zmd"))), (generation - 1) * rebuilt)
            self.assertEqual(len(list(self.root.glob("mir/*.zmw"))), 1)
            self.assertEqual(self.cargo_files(), before)

        # A subsequent caller edit must use the new dependency, even though
        # Cargo's target directory still holds the first version.
        lib.write_text(lib.read_text().replace("c == MARKER", "c == MARKER || c == 'x'"))
        self.warm_launch(log, "cx", False, *flags, rechecked=True)
        self.warm_launch(log, "cx", True, *flags)
        self.assertEqual(self.cargo_files(), before)

    def test_recheck_deps_errors_keep_previous_generation(self):
        parser, flags = self.dependency_workspace()
        previous = parser.read_text().replace("'a'", "'b'")
        self.check_dependency_failures(parser, flags, [
            ("pub fn is_rust_whitespace(c: char) -> bool { c }", b"E0308", 1),
            ("pub fn is_rust_whitespace(mut c: char) -> bool { let r=&c; c='y'; *r==c }", b"E0506", 1),
            (previous.replace("c == 'b'", 'option_env!("CARGO_PKG_NAME").is_some()'), b"ChangedInputs", 1),
            ("pub fn is_rust_whitespace(c: char) -> char { c }", b"E0308", 2),
            ("#[track_caller]\n" + previous, b"safe non-generic Rust fn(char) -> bool", 2),
            ("#[inline(always)] pub fn is_rust_whitespace(_: char) -> bool { true }", b"MissingNativeReference", 3),
        ])

    def test_recheck_transitive_errors_keep_previous_generation(self):
        _, leaf, flags = self.transitive_workspace()
        self.check_dependency_failures(leaf, flags, [
            ("pub fn accept(c: char) -> bool { c }", b"E0308", 1),
            ("pub fn accept(mut c: char) -> bool { let r=&c; c='y'; *r==c }", b"E0506", 1),
            ('pub fn accept(_: char) -> bool { option_env!("CARGO_PKG_NAME").is_some() }', b"ChangedInputs", 1),
            # The leaf is valid but the unchanged parser still expects a bool.
            ("pub fn accept(c: char) -> char { c }", b"E0308", 2),
        ], transitive=True)

    def test_recheck_shared_consumer_errors_keep_previous_generation(self):
        parser, leaf, flags = self.shared_workspace()
        # Give bridge and parser different interfaces to the same dependency
        # so each can fail independently after a successful leaf compilation.
        parser.write_text(parser.read_text().replace("leaf::accept", "leaf::direct"))
        accept = leaf.read_text()
        direct = "pub fn direct(c: char) -> bool { accept(c) }"
        leaf.write_text(accept + direct)
        self.check_dependency_failures(leaf, flags, [
            ("pub fn accept(c: char) -> char { c } pub fn direct(_: char) -> bool { true }", b"E0308", 2),
            (accept + "pub fn direct(c: char) -> char { c }", b"E0308", 3),
        ], consumers=("bridge",))

    def check_dependency_failures(self, path, flags, cases, *, transitive=False, consumers=()):
        transitive = transitive or bool(consumers)
        log = self.observe_tools()
        race_input = self.root / "parser" / consumers[0] / "lib.rs" if consumers else path
        race = self.mutate_after_root_analysis(log, race_input)
        self.warm_launch(log, "xa", False, *flags)
        before = self.cargo_files()
        old, new, answers = ("'x'", "'y'", "ya") if transitive else ("'a'", "'b'", "xb")
        self.edit_preserving_mtime(path, old, new)
        self.warm_launch(log, answers, False, *flags, dependency=True, transitive=transitive, consumers=consumers)
        previous = path.read_text()
        index, = self.root.glob("mir/*.zmw")
        saved = index.read_bytes()
        entries = {p: p.stat().st_mtime_ns for p in self.root.glob("*/*.zm?")}
        for source, reason, calls in cases:
            with self.subTest(source=source):
                path.write_text(source)
                log.write_text("")
                run = self.predicate("check", "--mir-cache=mir", "--warm", *flags)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(reason, run.stderr)
                self.assertFalse(run.stdout or events(run.stderr.decode()))
                self.check_dependency_tools(log.read_text(), calls, transitive=transitive, consumers=consumers)
                self.assertTrue(index.read_bytes() == saved)

        race.touch()
        path.write_text(previous.replace(new, "'z'"))
        race_source = race_input.read_text()
        log.write_text("")
        run = self.predicate("check", "--mir-cache=mir", "--warm", *flags)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(race_input.read_text(), race_source + "\n")
        self.assertNotIn(" cargo rustc ", log.read_text())
        self.assertFalse(run.stdout or events(run.stderr.decode()))
        self.assertTrue(index.read_bytes() == saved)
        self.assertEqual(entries, {p: p.stat().st_mtime_ns for p in self.root.glob("*/*.zm?")})
        self.assertEqual(self.cargo_files(), before)
        if consumers:
            race_input.write_text(race_source)
        path.write_text(previous)
        self.warm_launch(log, answers, True, *flags)

    def test_recheck_deps_rejects_rewritten_transitive_metadata(self):
        parser, flags = self.dependency_workspace()
        log = self.observe_tools()
        # Even identical bytes at the final check cannot rule out replacement
        # between the dependency and caller invocations.
        link = log.parent / "metadata"
        marker = self.mutate_after_root_analysis(log, link, action="touch")
        self.warm_launch(log, "xa", False, *flags)
        meta, = (self.root / "target").rglob("libleaf-*.rmeta")
        link.symlink_to(meta)
        marker.touch()
        self.edit_preserving_mtime(parser, "'a'", "'b'")
        log.write_text("")
        run = self.predicate("check", "--mir-cache=mir", "--warm", *flags)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"ChangedInputs", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))
        self.check_dependency_tools(log.read_text(), 3)
        self.assertFalse(list(self.root.glob("mir/*.zmd")))
        self.assertEqual(len(list(self.root.glob("adapters/*.zma"))), 1)

    def test_recheck_deps_damaged_private_artifact_requires_cargo(self):
        parser, flags = self.dependency_workspace()
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        previous = set(self.root.glob("mir/*.zmd"))
        self.edit_preserving_mtime(parser, "'a'", "'b'")
        self.warm_launch(log, "xb", False, *flags, dependency=True)
        self.damage_entry("mir", "zmd", previous)
        self.warm_launch(log, "xb", False, *flags)
        self.warm_launch(log, "xb", True, *flags)

    def test_recheck_transitive_parser_edit_keeps_verified_leaf(self):
        self.check_retained_dependencies(self.transitive_workspace())

    def test_recheck_shared_parser_edit_keeps_verified_consumer(self):
        workspace = self.shared_workspace()
        bridge = self.root / "parser/bridge/lib.rs"
        # Mark this archive so corruption only affects the retained consumer.
        bridge.write_text(bridge.read_text() + '#[used] static ID: [u8; 16] = *b"bridge-stamp-123";')
        self.check_retained_dependencies(workspace, consumers=("bridge",))

    def check_retained_dependencies(self, workspace, *, consumers=()):
        parser, leaf, flags = workspace
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        before = self.cargo_files()
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        self.warm_launch(log, "ya", False, *flags, transitive=True, consumers=consumers)
        pairs = set(self.root.glob("mir/*.zmd"))
        self.assertEqual(len(pairs), 2 + len(consumers))
        self.edit_preserving_mtime(parser, "'a'", "'b'")
        self.warm_launch(log, "yb", False, *flags, dependency=True)
        self.warm_launch(log, "yb", True, *flags)
        self.assertEqual(self.cargo_files(), before)

        # Leave the current parser intact and damage the earlier generation.
        self.assertEqual(len(set(self.root.glob("mir/*.zmd")) - pairs), 1)
        if consumers:
            pairs = {entry for entry in pairs if b"bridge-stamp-123" in entry.read_bytes()}
            self.assertEqual(len(pairs), 1)
        for entry in pairs:
            self.damage_file(entry)
        self.warm_launch(log, "yb", False, *flags)
        self.warm_launch(log, "yb", True, *flags)

    def test_recheck_transitive_rejects_temporary_search_input(self):
        _, leaf, flags = self.transitive_workspace()
        log = self.observe_tools()
        # Introduce an extra search candidate after compiling the leaf.
        # A final rescan alone would miss its removal by the next compiler.
        marker = log.parent / "inject"
        proxy = Path(self.env["ZRUST_RUSTC"])
        proxy.write_text(proxy.read_text().replace("exec ", "") +
                         f'marker={shlex.quote(str(marker))}\n'
                         'if test -f "$marker"; then\n'
                         '  case "$*" in\n'
                         '    *"--crate-name leaf "*) touch "$(cat "$marker")" ;;\n'
                         '    *"--crate-name parser "*) rm -f "$(cat "$marker")" ;;\n'
                         '  esac\nfi\n')
        self.warm_launch(log, "xa", False, *flags)
        parser, = [line for line in log.read_text().splitlines() if "--crate-name parser " in line]
        search = next(arg.removeprefix("dependency=") for arg in shlex.split(parser) if arg.startswith("dependency="))
        folder = Path(search)
        folder.mkdir(parents=True, exist_ok=True)
        marker.write_text(str(folder / "libextra.rmeta"))
        log.write_text("")
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        run = self.predicate("check", "--mir-cache=mir", "--warm", *flags)
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"ChangedInputs", run.stderr)
        self.assertFalse(run.stdout or events(run.stderr.decode()))
        self.check_dependency_tools(log.read_text(), 1, transitive=True)
        self.assertFalse(list(self.root.glob("mir/*.zmd")))

    def test_recheck_transitive_combined_edits_require_cargo(self):
        parser, leaf, flags = self.transitive_workspace()
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        self.edit_preserving_mtime(parser, "'a'", "'b'")
        self.warm_launch(log, "yb", False, *flags)
        self.edit_preserving_mtime(leaf, "'y'", "'z'")
        lib = self.root / "lib.rs"
        lib.write_text("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) || c == 'p' }")
        self.warm_launch(log, "zbp", False, *flags)
        self.warm_launch(log, "zbp", True, *flags)

    def test_recheck_shared_combined_edits_require_cargo(self):
        parser, leaf, flags = self.shared_workspace()
        bridge = parser.parent / "bridge/lib.rs"
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        bridge.write_text(bridge.read_text().replace("leaf::accept(c)", "!leaf::accept(c)"))
        self.warm_launch(log, "a", False, *flags)
        self.assertFalse(list(self.root.glob("mir/*.zmd")))
        self.warm_launch(log, "a", True, *flags)

    def test_recheck_shared_consumer_edit_after_private_build_requires_cargo(self):
        parser, leaf, flags = self.shared_workspace()
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        self.warm_launch(log, "ya", False, *flags, consumers=("bridge",))
        bridge = parser.parent / "bridge/lib.rs"
        self.edit_preserving_mtime(bridge, "leaf::accept(c)", "c == 'z'".ljust(len("leaf::accept(c)")))
        self.warm_launch(log, "a", False, *flags)
        self.warm_launch(log, "a", True, *flags)

    def test_recheck_shared_renamed_edge_requires_cargo(self):
        workspace = self.shared_workspace()
        bridge = self.root / "parser/bridge"
        manifest = bridge / "Cargo.toml"
        manifest.write_text(manifest.read_text().replace("leaf = {", 'other = { package = "leaf",'))
        source = bridge / "lib.rs"
        source.write_text(source.read_text().replace("leaf::", "other::"))
        self.lock_workspace()
        self.check_transitive_fallback(workspace)

    def test_recheck_shared_missing_consumer_recipe_requires_cargo(self):
        _, leaf, flags = self.shared_workspace()
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        # Reseed from fresh Cargo artifacts. The rlib alone cannot replace
        # the missing compiler invocation, even when caller MIR is reusable.
        self.damage_entry("mir", "zmw")
        self.warm_launch(log, "xa", False, *flags, mir_hit=True)
        self.assertNotIn("--crate-name bridge ", log.read_text())
        self.warm_launch(log, "xa", True, *flags)
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        self.warm_launch(log, "ya", False, *flags)
        self.assertFalse(list(self.root.glob("mir/*.zmd")))
        self.warm_launch(log, "ya", True, *flags)

    def test_recheck_shared_nested_consumer_requires_cargo(self):
        workspace = self.shared_workspace(("bridge", "peer"))
        # Peer additionally imports bridge. Replaying them as independent
        # consumers would give peer a stale bridge from Cargo.
        peer = self.root / "parser/peer/lib.rs"
        with peer.with_name("Cargo.toml").open("a") as manifest:
            manifest.write('bridge = { path = "../bridge" }\n')
        peer.write_text("pub fn accept(c: char) -> bool { leaf::accept(c) && bridge::accept(c) }")
        self.lock_workspace()
        self.check_transitive_fallback(workspace)

    def test_recheck_transitive_missing_selection_requires_cargo(self):
        self.check_transitive_fallback(self.transitive_workspace("missing"))

    def test_recheck_transitive_diamond_requires_cargo(self):
        # The bridge also consumes the leaf. Rebuilding only the parser
        # would leave two different leaf generations in the same graph.
        self.check_transitive_fallback(self.transitive_workspace(consumers=("bridge",)))

    def check_transitive_fallback(self, workspace):
        _, leaf, flags = workspace
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.warm_launch(log, "xa", True, *flags)
        self.edit_preserving_mtime(leaf, "'x'", "'y'")
        self.warm_launch(log, "ya", False, *flags)
        self.assertFalse(list(self.root.glob("mir/*.zmd")))
        self.warm_launch(log, "ya", True, *flags)

    def test_recheck_deps_other_inputs_require_cargo(self):
        parser, flags = self.dependency_workspace()
        config = self.root / ".cargo/config.toml"
        config.parent.mkdir()
        config.write_text("[net]\noffline=true\n# a\n")
        log = self.observe_tools()
        self.warm_launch(log, "xa", False, *flags)
        self.edit_preserving_mtime(parser, "'a'", "'b'")
        self.warm_launch(log, "xb", False, *flags, dependency=True)
        self.edit_preserving_mtime(parser.parent / "leaf/lib.rs", "'x'", "'y'")
        self.warm_launch(log, "yb", False, *flags)
        lib = self.root / "lib.rs"
        lib.write_text("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) || c == 'p' }")
        self.edit_preserving_mtime(parser, "'b'", "'c'")
        self.warm_launch(log, "ycp", False, *flags)
        self.edit_preserving_mtime(config, "# a", "# b")
        self.edit_preserving_mtime(parser, "'c'", "'d'")
        self.warm_launch(log, "ydp", False, *flags)
        self.warm_launch(log, "ydp", True, *flags)

    def test_stale_dependency_stops_before_binding(self):
        self.library("pub fn check(c: char) -> bool { parser::is_rust_whitespace(c) }",
                     parser="pub fn is_rust_whitespace(_: char) -> bool { true }")
        # Change the selected artifact *after* rustc has emitted the checked graph.
        spy = self.root / "replace"
        spy.write_text('#!/bin/sh\nset -eu\n"' + RUSTC + '" "$@"\n'
                       'for arg do case "$arg" in parser=*) printf x >> "${arg#parser=}";; esac; done\n')
        spy.chmod(0o700)
        self.env["ZRUST_RUSTC"] = str(spy)
        run = self.predicate("check", "--native=parser::is_rust_whitespace")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"StaleNativeArtifact", run.stderr)
        self.assertFalse(run.stdout)
        self.assertEqual([name for name, _ in events(run.stderr.decode())], ["frontend_done", "prepared"])

    def test_native_requires_a_real_archive_reference(self):
        self.library("pub fn check(c: char) -> bool { !parser::is_rust_whitespace(c) }",
                     parser="#[inline(always)] pub fn is_rust_whitespace(_: char) -> bool { true }")
        for extra in ([], ["--adapter-cache=cache"]):
            run = self.predicate("check", "--native=parser::is_rust_whitespace", *extra)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(b"MissingNativeReference", run.stderr)
            self.assertFalse(run.stdout or list(self.root.glob("cache/*.zma")))
            self.assertEqual([name for name, _ in events(run.stderr.decode())], ["frontend_done", "prepared"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
