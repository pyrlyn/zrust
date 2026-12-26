import json
import os
import subprocess
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
from types import SimpleNamespace

import bench_cargo as runner
import cargo_fixture


class CargoTrials(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def test_target_and_store_hardlinks(self):
        a = self.root / "a"
        a.write_bytes(b"x" * 42)
        (self.root / "store").mkdir()
        os.link(a, self.root / "store/link")
        self.assertEqual(runner.disk(self.root)["logical"], 42)
        self.assertEqual(runner.disk(self.root)["allocated"], a.stat().st_blocks * 512)

    def test_edit_oracles(self):
        cargo_fixture.create(self.root, "workspace")
        steps = list(cargo_fixture.sequence(self.root, "workspace"))
        self.assertEqual([n for _, n, _ in steps], [1000012, 1000012, 2000012, 1000012, 1000013, 1000014, 1000013])
        self.assertEqual((self.root / "input").read_text(), "4")

    def test_no_ambient_cache_or_profile(self):
        with patch.dict(os.environ, RUSTC_WRAPPER="cache", CARGO_PROFILE_DEV_DEBUG="0",
                        CARGO_BUILD_BUILD_DIR="elsewhere", FORGE_STORE="/shared"), patch.object(
                            runner.bench_tokio, "toolchain_rustc", return_value="/rust/channel-host/bin/rustc"):
            _, env = runner.setup("zrust", SimpleNamespace(sdk=None, trace=False, cross=False), self.root)
        self.assertEqual(env["RUSTUP_TOOLCHAIN"], "channel-host")
        self.assertEqual(env["CARGO_TARGET_DIR"], str(self.root / "storage/target"))
        for key in ("RUSTC_WRAPPER", "CARGO_PROFILE_DEV_DEBUG", "CARGO_BUILD_BUILD_DIR", "FORGE_STORE",
                    "ZRUST_CRATE_CACHE", "ZRUST_OBJECT_CACHE"):
            self.assertNotIn(key, env)

    def test_cross_sets_the_crate_and_object_caches(self):
        with patch.object(runner.bench_tokio, "toolchain_rustc", return_value="/rust/channel-host/bin/rustc"):
            args = SimpleNamespace(sdk=None, trace=False, cross=True, base=None)
            _, env = runner.setup("zrust", args, self.root)
        self.assertEqual(env["ZRUST_OBJECT_CACHE"], str(self.root / "storage/objects"))
        self.assertEqual(env["ZRUST_CRATE_CACHE"], str(self.root / "storage/crates"))
        other = self.root / "other"
        other.mkdir()
        with patch.object(runner.bench_tokio, "toolchain_rustc", return_value="/rust/channel-host/bin/rustc"):
            _, env = runner.setup("zrust", SimpleNamespace(sdk=None, trace=False, cross=False, base=None), other)
        self.assertNotIn("ZRUST_CRATE_CACHE", env)
        self.assertNotIn("ZRUST_OBJECT_CACHE", env)

    def test_replayed_stderr_is_not_new_work(self):
        log = self.root / "log"
        log.write_text("zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 "
                       "llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0\n"
                       + json.dumps(dict(reason="compiler-artifact", fresh=True)) + "\n")
        cache = self.root / "cache"
        cache.touch()
        result = runner.observe(log, cache)
        self.assertTrue(result["replay_possible"])
        self.assertEqual(result["audit"]["invocations"], 0)

    def test_failed_trials_do_not_yield_a_median(self):
        rows = [dict(case="cli", tool="zrust", profile="debug", step="body", rc=rc, ms=10, total={})
                for rc in (0, 1)]
        self.assertNotIn("ms", next(runner.summary(rows)))

    def test_only_new_temporary_outputs(self):
        from argparse import ArgumentTypeError
        self.assertEqual(runner.create_output(self.root / "trial"), self.root.resolve() / "trial")
        with self.assertRaises(FileExistsError):
            runner.create_output(self.root / "trial")
        (self.root / "shared").mkdir()
        (self.root / "shared").chmod(0o777)
        for path in (self.root / "../other", self.root / "shared/result"):
            with self.assertRaises(ArgumentTypeError):
                runner.create_output(path)
        # A directory of someone else's. Not a system one: root owns those, and the tests may run as root.
        with patch.object(runner.os, "getuid", return_value=os.getuid() + 1), self.assertRaises(ArgumentTypeError):
            runner.create_output(self.root / "theirs")
        self.assertFalse((self.root / "theirs").exists())

    def test_unverified_forge_is_rejected(self):
        (self.root / "bin").mkdir()
        (self.root / "bin/forge").write_text("unknown")
        with self.assertRaises(ValueError):
            runner.verify_forge(self.root.resolve())

    def test_forge_backend_matches_the_host(self):
        suffix = ".dylib" if os.sys.platform == "darwin" else ".so"
        path = runner.forge_backend(self.root)
        self.assertEqual(path.name, "librustc_codegen_forge" + suffix)
        self.assertEqual(path.parent.name, "backend")

    def test_forge_release_pin(self):
        self.assertEqual(runner.FORGE_RELEASE, ("8df6d5b6ec4eaeced5cf2ca24384caf62c3503e9", "v0.2.4"))
        self.assertEqual(runner.STABLE, "1.101.0")
        self.assertEqual(runner.FORGE_MACOS_ARM64["bin/forge"],
                         "6fc149f63db4baaa6396954d47472b768d2a2e77a5ee816458df3898a68f9b51")

    def test_timed_runs_do_not_walk_the_target(self):
        with patch.object(runner, "disk", wraps=runner.disk) as walk:
            row = runner.measure(["true"], self.root, dict(os.environ), self.root, self.root / "log")
        self.assertNotIn("peak", row)
        self.assertEqual(walk.call_count, 2)  # the final total and target, after the process exited
        row = runner.measure(["sleep", "0.1"], self.root, dict(os.environ), self.root, self.root / "log", True)
        self.assertGreaterEqual(row["peak"], row["total"]["allocated"])

    def test_frontends(self):
        self.assertEqual(runner.frontend("forge"), runner.STABLE)
        self.assertEqual(runner.frontend("zrust"), runner.bench_tokio.NIGHTLY_TOOLCHAIN)

    def test_timings(self):
        text = "time: 0.005; rss: 42MB  run_linker\ntime: 1.234; rss: 10MB  parse_crate"
        self.assertEqual(runner.phases(text), [["0.005", "run_linker"]])

    def test_rust_analyzer_edits_are_each_visible(self):
        import cargo_external
        path, old, _ = cargo_external.RUST_ANALYZER["body"]
        (self.root / path).parent.mkdir(parents=True)
        (self.root / path).write_text(f"fn fmt() {{\n        {old}\n}}\n")
        (self.root / cargo_external.RUST_ANALYZER["api"]).parent.mkdir(parents=True)
        (self.root / cargo_external.RUST_ANALYZER["api"]).write_text("pub struct S;\n")
        steps = []
        for name, marker, _ in cargo_external.sequence(self.root, 3):
            steps.append((name, marker))
            if name == "body":
                self.assertIn(f'"{{}}{marker}"', (self.root / path).read_text())
        self.assertEqual(steps, [("clean", ""), ("noop", ""), ("body", "-zr1"), ("body", "-zr2"), ("body", "-zr3"),
                                 ("api", "-zr3")])
        self.assertIn("pub fn zrust_bench_api", (self.root / cargo_external.RUST_ANALYZER["api"]).read_text())

    def test_rust_analyzer_version_oracle(self):
        import cargo_external
        cargo_external.check_version(b"rust-analyzer 0.0.0-zr2 (abc 2026-12-07)\n", "-zr2")
        cargo_external.check_version(b"rust-analyzer 0.0.0\n", "")
        for stdout, marker in [(b"rust-analyzer 0.0.0-zr1\n", "-zr2"), (b"rust-analyzer 0.0.0-zr1\n", ""),
                               (b"rust-analyzer 0.0.0\n", "-zr1"), (b"", "")]:
            with self.assertRaises(RuntimeError):
                cargo_external.check_version(stdout, marker)

    def test_external_source_is_the_pinned_checkout_itself(self):
        import cargo_external
        repo = self.root / "repo"
        (repo / "sub").mkdir(parents=True)
        (repo / "sub" / "f").write_text("x")
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", str(repo)], check=True)
        subprocess.run([*git, "-C", str(repo), "add", "."], check=True)
        subprocess.run([*git, "-C", str(repo), "commit", "-qm", "c"], check=True)
        with self.assertRaisesRegex(ValueError, "not the pinned"):
            cargo_external.create(self.root / "copy", repo)
        with self.assertRaisesRegex(ValueError, "not the top"):
            cargo_external.create(self.root / "copy", repo / "sub")
        self.assertFalse((self.root / "copy").exists())

    def test_external_source_excludes_ignored_inputs(self):
        import cargo_external
        repo = self.root / "repo"
        repo.mkdir()
        git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q"], check=True)
        (repo / ".gitignore").write_text(".cargo/\ntarget/\n")
        (repo / "file with spaces.txt").write_text("pinned")
        subprocess.run([*git, "add", "."], check=True)
        subprocess.run([*git, "commit", "-qm", "pinned"], check=True)
        for directory in (".cargo", "target"):
            ignored = repo / directory
            ignored.mkdir()
            (ignored / "config.toml").write_text("local, not pinned")
        commit = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
        subprocess.run([*git, "update-index", "--assume-unchanged", "file with spaces.txt"], check=True)
        (repo / "file with spaces.txt").write_text("local")
        destination = self.root / "copy"
        with patch.dict(cargo_external.RUST_ANALYZER, commit=commit):
            cargo_external.create(destination, repo)
        self.assertEqual((destination / "file with spaces.txt").read_text(), "pinned")
        self.assertTrue((destination / ".gitignore").exists())
        for directory in (".git", ".cargo", "target"):
            self.assertFalse((destination / directory).exists())

    def test_breakpoint_resolved_by_location(self):
        import cargo_external
        file, line, function = cargo_external.RUST_ANALYZER["breakpoint"]
        listing = (
            "1: file = 'version.rs', line = 28, exact_match = 0, locations = 2\n"
            "  1.1: where = rust-analyzer`project_model::toolchain_info::version::get + 1028 at version.rs:28:9\n"
            f"  1.2: where = rust-analyzer`{function} + 28 at version.rs:28:9, address = 0x1, unresolved\n")
        self.assertTrue(runner.breakpoint_resolved(listing, file, line, function))
        # Only the other crate's file: the line exists, but not in the function the edits change.
        self.assertFalse(runner.breakpoint_resolved(listing.rsplit("  1.2", 1)[0], file, line, function))
        self.assertFalse(runner.breakpoint_resolved("Breakpoint 1: 5 locations.\n", file, line, function))
        self.assertFalse(runner.breakpoint_resolved("  1.1: where = x`main + 4 at main.rs:30:5\n", "main.rs", 3))
        self.assertTrue(runner.breakpoint_resolved("  1.1: where = x`main + 4 at main.rs:3:5\n", "main.rs", 3))

    def test_large_trial_breaks_on_the_executable_value_line(self):
        root = self.root.resolve()
        binary = root / "storage/target/debug/probe"
        binary.parent.mkdir(parents=True)
        binary.touch()
        args = SimpleNamespace(stock=root / "cargo", jobs=1, trace=False, peak=False, cross=False, check=True)
        seen = []

        def run(argv, **kwargs):
            if argv[:2] == ["xcrun", "lldb"]:
                seen.append(argv)
                return SimpleNamespace(returncode=0, stdout="1.1: where = probe`probe::value at main.rs:131:5")
            return SimpleNamespace(returncode=0)

        with patch.object(runner, "setup", return_value=(args.stock, {})), \
                patch.object(runner, "measure", side_effect=lambda *a: dict(rc=0, ms=0)), \
                patch.object(runner, "observe", return_value={}), \
                patch.object(runner, "verify", return_value={}), \
                patch.object(runner.subprocess, "run", side_effect=run), \
                patch.object(runner.sys, "platform", "darwin"):
            rows = list(runner.trial(args, root, "large", "debug", "nightly", 0))
        self.assertEqual(len(seen), 1)
        self.assertIn("breakpoint set -f main.rs -l 131", seen[0])
        self.assertEqual(next(row["rc"] for row in rows if row["step"] == "breakpoint"), 0)

    def test_no_version_manager_shims(self):
        with patch.dict(os.environ, PATH="/home/u/.local/share/mise/shims:/usr/bin"), patch.object(
                runner.bench_tokio, "toolchain_rustc", return_value="/rust/channel-host/bin/rustc"):
            _, env = runner.setup("nightly", SimpleNamespace(sdk=None, trace=False, cross=False), self.root)
        self.assertEqual(env["PATH"], "/rust/channel-host/bin:/usr/bin")
