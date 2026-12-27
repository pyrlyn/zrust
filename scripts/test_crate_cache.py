#!/usr/bin/env python3
"""ZRUST_CRATE_CACHE restores a crate in a second checkout, and never one that was compiled from something else."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = "fn main() { println!(\"cache-hit\"); }\n"
MANIFEST = "[package]\nname = \"probe\"\nversion = \"0.1.0\"\nedition = \"2021\"\n"


def write_crate(path: Path, source: str = SOURCE, main: str = "main.rs") -> Path:
    src = path / "src"
    src.mkdir(parents=True)
    (path / "Cargo.toml").write_text(MANIFEST)
    (path / "Cargo.lock").write_text("#\n")
    (src / main).write_text(source)
    return src / main


def rustc(crate: Path, out: Path, cache: Path, zrust: Path, *args: str, name: str = "probe", main: str = "main.rs",
          kind: str = "bin", extra: str = "-cc", **variables: str) -> subprocess.CompletedProcess:
    """The rustc of one Cargo unit: the paths stay as they are spelled, under a symbolic link too."""
    out.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ)
    env.update(
        ZRUST_CRATE_CACHE=str(cache),
        ZRUST_CACHE_VERBOSE="1",
        CARGO_MANIFEST_DIR=str(crate),
        CARGO_PKG_NAME=name,
        CARGO_PKG_VERSION="0.1.0",
        CARGO_TARGET_DIR=str(out),
    )
    env.update(variables)
    return subprocess.run(
        [
            str(zrust),
            str(crate / "src" / main),
            "--crate-name",
            name,
            "--crate-type",
            kind,
            "--emit=dep-info,link",
            f"-Cextra-filename={extra}",
            f"--out-dir={out}",
            *args,
        ],
        cwd=crate,
        env=env,
        capture_output=True,
        text=True,
        timeout=120,
    )


def driver() -> Path:
    if len(sys.argv) > 1 and not sys.argv[1].startswith("-"):
        return Path(sys.argv[1])
    return ROOT / "zig-out" / "bin" / "zrust-rustc"


class CrateCacheWorktree(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = driver()
        if not path.is_file():
            raise unittest.SkipTest(f"missing {path}; build ZRust first")
        cls.driver = path.resolve()

    def test_second_checkout_restores_the_crate(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            self.check_second_checkout(Path(tmp))

    def test_checkouts_under_a_symbolic_link_share_the_cache(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            real = Path(tmp) / "real"
            link = Path(tmp) / "link"
            real.mkdir()
            try:
                link.symlink_to(real, target_is_directory=True)
            except OSError as err:
                self.skipTest(f"no symbolic links here: {err}")
            self.check_second_checkout(link)

    def check_second_checkout(self, root: Path):
        a, b, cache = root / "a", root / "b", root / "cache"
        write_crate(a)
        shutil.copytree(a, b)
        self.assertFalse(self.compile(a, root / "out-a", cache))
        self.assertTrue(any(root.joinpath("out-a").iterdir()), "first rustc wrote no output")
        self.assertTrue(self.compile(b, root / "out-b", cache), f"cache={list(cache.rglob('*'))}")
        self.assertEqual(self.run_binary(root / "out-b"), "cache-hit\n")

    def compile(self, crate: Path, out: Path, cache: Path, *args: str, **options: str) -> bool:
        """Compile a crate, and say whether the cache answered."""
        done = rustc(crate, out, cache, self.driver, *args, **options)
        self.assertEqual(done.returncode, 0, done.stderr[-1500:] + done.stdout[-750:])
        return "crate cache: hit" in done.stderr

    def run_binary(self, out: Path) -> str:
        binary = out / ("probe-cc.exe" if os.name == "nt" else "probe-cc")
        ran = subprocess.run([str(binary)], capture_output=True, text=True, timeout=30)
        self.assertEqual(ran.returncode, 0, ran.stderr)
        return ran.stdout

    def test_a_changed_dependency_is_compiled_in(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            root = Path(tmp)
            dep, app, out, cache = root / "dep", root / "app", root / "out", root / "cache"
            text = write_crate(dep, 'pub fn text() -> &\'static str { "old" }\n', "lib.rs")
            write_crate(app, "fn main() { println!(\"{}\", dep::text()); }\n")

            def build() -> tuple[bool, bool]:
                lib = self.compile(dep, out, cache, name="dep", main="lib.rs", kind="lib", extra="-0000000000000001")
                return lib, self.compile(app, out, cache, "--extern", f"dep={out / 'libdep-0000000000000001.rlib'}",
                                         "-L", f"dependency={out}")

            self.assertEqual(build(), (False, False))
            self.assertEqual(self.run_binary(out), "old\n")
            self.assertEqual(build(), (True, True), "nothing changed")
            text.write_text('pub fn text() -> &\'static str { "new" }\n')
            build()
            self.assertEqual(self.run_binary(out), "new\n")

    def test_a_changed_dependency_of_a_dependency_is_linked_in(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            root = Path(tmp)
            low, mid, app, out, cache = root / "low", root / "mid", root / "app", root / "out", root / "cache"
            # Only a body behind `inline(never)` changes: `mid` calls it and holds none of its code.
            body = '#[inline(never)]\npub fn text() -> &\'static str {{ "{}" }}\n'
            text = write_crate(low, body.format("old"), "lib.rs")
            write_crate(mid, "#[inline(never)]\npub fn text() -> &'static str { low::text() }\n", "lib.rs")
            write_crate(app, "fn main() { println!(\"{}\", mid::text()); }\n")

            def build():
                self.compile(low, out, cache, name="low", main="lib.rs", kind="lib", extra="-0000000000000001")
                self.compile(mid, out, cache, "--extern", f"low={out / 'liblow-0000000000000001.rlib'}",
                             "-L", f"dependency={out}", name="mid", main="lib.rs", kind="lib",
                             extra="-0000000000000002")
                self.compile(app, out, cache, f"--extern=mid={out / 'libmid-0000000000000002.rlib'}",
                             f"-Ldependency={out}")

            build()
            self.assertEqual(self.run_binary(out), "old\n")
            text.write_text(body.format("new"))
            build()
            self.assertEqual(self.run_binary(out), "new\n")

    def test_generated_sources_and_package_variables_are_inputs(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            root = Path(tmp)
            crate, out, cache, generated = root / "a", root / "out", root / "cache", root / "generated"
            write_crate(crate, 'include!(concat!(env!("OUT_DIR"), "/text.rs"));\n'
                               'fn main() { println!("{TEXT} {}", env!("CARGO_PKG_DESCRIPTION")); }\n')
            generated.mkdir()

            def build(text: str, description: str) -> str:
                (generated / "text.rs").write_text(f'const TEXT: &str = "{text}";\n')
                self.compile(crate, out, cache, OUT_DIR=str(generated), CARGO_PKG_DESCRIPTION=description)
                return self.run_binary(out)

            self.assertEqual(build("old", "one"), "old one\n")
            self.assertEqual(build("new", "one"), "new one\n")
            self.assertEqual(build("new", "two"), "new two\n")

    def test_inputs_the_key_does_not_name_are_not_cached(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            root = Path(tmp)
            crate, out, cache = root / "a", root / "out", root / "cache"
            write_crate(crate, 'const TEXT: &str = include_str!("../../shared.txt");\n'
                               'fn main() { println!("{TEXT} {:?}", option_env!("ZR_CC_TEXT")); }\n')

            def build(text: str, **variables: str) -> str:
                (root / "shared.txt").write_text(text)
                self.compile(crate, out, cache, **variables)
                return self.run_binary(out)

            self.assertEqual(build("old"), "old None\n")
            self.assertEqual(build("new"), "new None\n")
            self.assertEqual(build("new", ZR_CC_TEXT="set"), 'new Some("set")\n')

    def test_a_program_that_holds_its_checkout_stays_in_it(self):
        with tempfile.TemporaryDirectory(prefix="zr-cc-") as tmp:
            root = Path(tmp)
            # The second path is longer: rewriting it inside the program would move everything after it.
            a, b, cache = root / "a", root / "a-checkout-with-a-longer-name", root / "cache"
            write_crate(a, 'fn main() { println!("{}", env!("CARGO_MANIFEST_DIR")); }\n')
            shutil.copytree(a, b)
            for crate, out in ((a, root / "out-a"), (b, root / "out-b")):
                self.assertFalse(self.compile(crate, out, cache), "another checkout's program was restored")
                self.assertEqual(self.run_binary(out), f"{crate}\n")
                self.assertTrue(self.compile(crate, out, cache), "the same checkout can have it back")
                self.assertEqual(self.run_binary(out), f"{crate}\n")


if __name__ == "__main__":
    unittest.main(argv=[sys.argv[0]])
