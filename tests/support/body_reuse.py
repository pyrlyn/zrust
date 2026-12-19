"""Require live compiler calls, matching metadata and observable behavior on every edit."""
import argparse
import os
import shlex
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path("scripts").resolve()))
import backend_audit
from bench_growth import manifest

DRIVER = Path("zig-out/bin/zrust").resolve()
HEADER = b"rust\x00\x00\x00\x0c"


def counter(out, compiler):
    wrapper = out / "count-rustc"
    log = out / "live"
    wrapper.write_text(f"""#!/bin/sh
if [ "$2" = "--crate-name" ]; then echo "$3" >> {shlex.quote(str(log))}; fi
if [ "$2" = "--crate-name" ] && [ "$3" = c0 ] && [ -e {shlex.quote(str(out / "hold"))} ]; then
    {shlex.quote(compiler)} "$@" || exit $?
    n=0
    while ! grep -qx c1 {shlex.quote(str(log))}; do
        n=$((n+1))
        if [ "$n" -gt 200 ]; then echo "API miss waited for the leaf" >&2; exit 1; fi
        sleep 0.05
    done
    exit 0
fi
exec {shlex.quote(compiler)} "$@"
""")
    wrapper.chmod(0o755)
    return wrapper


def metadata(target, name):
    path = max(target.glob(f"aarch*/debug/build/{name}/*/out/lib{name}-*.rmeta"), key=lambda p: p.stat().st_mtime_ns)
    data = path.read_bytes()
    archive = path.with_suffix(".rlib")
    # Apple's archive member is a Mach-O object containing the rustc stub.
    stub = subprocess.check_output(["ar", "-p", archive, "lib.rmeta"])
    start = stub.index(HEADER)
    assert data.startswith(HEADER) and len(data) >= 40 and data[24:40] == stub[start + 24:start + 40]
    return data[24:40], path.stat().st_ino, archive.stat().st_ino


def workspace(root, compact):
    log = root / "live"
    real = subprocess.check_output(["rustup", "which", "rustc"], text=True).strip()
    wrapper = counter(root, real)
    env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST"))}
    env.update(CARGO_HOME=str(root / "home"), CARGO_INCREMENTAL="1", CARGO_NET_OFFLINE="true",
               ZRUST_BACKEND_AUDIT="1", CARGO_TARGET_DIR=str(root / "target"),
               ZRUST_REUSE_VERBOSE="1", ZRUST_BODY_REUSE="1", ZRUST_RUSTC=str(wrapper))
    if compact:
        env["ZRUST_REUSE_COMPACT"] = "1"
    (root / "Cargo.toml").write_text('[workspace]\nmembers=["c0","c1","app"]\nresolver="2"\n')
    for package, uses in (("c0", []), ("c1", [0]), ("app", [1])):
        (root / package / "src").mkdir(parents=True)
        (root / package / "Cargo.toml").write_text(manifest(package, uses))
    with (root / "c0/Cargo.toml").open("a") as stream:
        stream.write("[features]\nextra=[]\n")
    for name, dep in (("c1", "c0"), ("app", "c1")):
        with (root / name / "Cargo.toml").open("a") as stream:
            stream.write(f'[features]\nextra=["{dep}/extra"]\n')
    low = root / "c0/src/lib.rs"
    mid = root / "c1/src/lib.rs"
    low.write_text("""fn hidden() -> u32 { 10 }
pub fn value() -> u32 { hidden() }
pub fn generic<T>() -> u32 { 20 }
#[inline] pub fn inline() -> u32 { 30 }
pub const NUMBER: u32 = 40;
pub const fn fixed() -> u32 { 50 }
#[macro_export] macro_rules! plus { () => { 60 } }
pub fn feature() -> u32 { if cfg!(feature = "extra") { 1 } else { 0 } }
""")
    mid.write_text("""fn unused_warning() {}
pub fn answer() -> u64 {
    const VALUE: u32 = c0::fixed();
    c0::value() as u64 + (c0::generic::<u8>() + c0::inline() + c0::NUMBER + VALUE + c0::plus!() + c0::feature()) as u64
}
""")
    (root / "app/src/main.rs").write_text('fn main() { println!("{}", c1::answer()); }\n')
    flags = ["-j2"]

    def build(scenario, expected, hit=False):
        log.write_text("")
        result = subprocess.run([DRIVER, "cargo", "build", "-p", "app", *flags], cwd=root,
                                env=env, capture_output=True, text=True, timeout=90)
        errors = result.stderr
        assert result.returncode == 0 and "unused_warning" in errors, errors
        runs = log.read_text().splitlines()
        assert runs == (["c0", "app"] if hit else ["c0", "c1", "app"]), (runs, errors)
        assert ("zrust-reuse c1 hit" in errors) == hit, errors
        if scenario in ("API", "prepared API"):
            assert "zrust-reuse c1 InterfaceChanged" in errors, errors
        if scenario.startswith("prepared "):
            assert "prepared Cargo set" in errors and "files in " in errors, errors
        target = max((root / "target").glob("zrust-*"), key=lambda p: (p / "aarch64-apple-darwin/debug/app").stat().st_mtime_ns)
        binary = target / "aarch64-apple-darwin/debug/app"
        assert binary.read_text().startswith("#!/bin/sh\n# Written by zrust-jit-ld")
        answer = subprocess.check_output([binary], text=True).strip()
        assert answer == str(expected), (answer, errors)
        audit = backend_audit.read(errors.splitlines())
        assert audit and all(map(backend_audit.native_invocation, audit)), errors
        print(scenario, answer, "rustc", *runs, flush=True)
        return metadata(target, "c0"), metadata(target, "c1")

    def replace(old, new):
        text = low.read_text()
        assert text.count(old) == 1
        low.write_text(text.replace(old, new))

    first, parent = build("sources", 210)
    replace("{ 10 }", "{ 11 }")
    second, reused = build("body", 211, True)
    assert first[0] == second[0] and parent == reused
    for scenario, old, new, answer in (
        ("API", "-> u32 { hidden() }", "-> u64 { hidden() as u64 + 1 }", 212),
        ("generic", "20", "21", 213),
        ("inline", "30", "31", 214),
        ("constant", "40", "41", 215),
        ("const fn", "50", "51", 216),
        ("macro", "60", "61", 217),
    ):
        replace(old, new)
        # The driver still holds c0's proof lock until its child exits. A
        # definite API miss must be able to start c1 while that lock is held.
        if scenario == "API":
            (root / "hold").touch()
        current, _ = build(scenario, answer)
        if scenario == "API":
            (root / "hold").unlink()
        assert current[0] != second[0]
        second = current
        if scenario == "API":
            replace("{ 11 }", "{ 12 }")
            build("body after API", 213, True)
            replace("{ 12 }", "{ 11 }")
            build("undo body", 212, True)
    replace("{ 11 }", "{ 12 }")
    blob = next((root / "target").glob("*/aarch*/debug/build/c1/*/zrust-reuse/*.zr"))
    blob.unlink()
    blob.write_bytes(b"incomplete")
    build("damaged", 218)
    low.write_text("\n" + low.read_text().replace("{ 12 }", "{ 13 }"))
    build("moved lines", 219)
    replace("{ 13 }", "{ 14 }")
    env["ZRUST_REUSE_INPUT"] = "changed"
    build("env", 220)
    replace("{ 14 }", "{ 15 }")
    mid.write_text(mid.read_text().replace("as u64\n", "as u64 + 1\n"))
    build("dependent", 222)
    replace("{ 15 }", "{ 16 }")
    env["ZRUST_TEST_FAIL_RMETA"] = "1"
    failed = subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, env=env, capture_output=True, timeout=90)
    assert failed.returncode and b"cannot publish metadata hash" in failed.stderr, failed.stderr
    assert not list((root / "target").glob("*/aarch*/debug/build/c0/*/out/zrust-interface"))
    del env["ZRUST_TEST_FAIL_RMETA"]
    build("retry", 223, True)
    flags.extend(["--features", "extra"])
    build("feature", 224)
    # The installed compiler remains pinned. Change the version reported by the
    # configured compiler at the same path, with all project sources unchanged.
    before = set((root / "target").glob("zrust-*"))
    version = subprocess.check_output([wrapper, "-vV"], text=True)
    release = next(line.split()[1] for line in version.splitlines() if line.startswith("release: "))
    major, minor, _ = release.split(".", 2)
    changed = version.replace(release, f"{major}.{int(minor) + 1}.0-nightly")
    assert changed != version
    wrapper.write_text(wrapper.read_text().replace(
        "#!/bin/sh\n", f'#!/bin/sh\nif [ "$1" = "-vV" ]; then printf %s {shlex.quote(changed)}; exit 0; fi\n'))
    assert subprocess.check_output([wrapper, "-vV"], text=True) == changed
    build("toolchain version", 224)
    assert len(set((root / "target").glob("zrust-*")) - before) == 1

    # Start with a fresh target. Capture only a single payload for each output.
    (root / "target").rename(root / "old")
    store = root / "sets"
    env["ZRUST_CARGO_SETS"] = str(store)
    subprocess.run([DRIVER, "cargo", "prepare", "-p", "app", *flags], cwd=root, env=env,
                   check=True, capture_output=True, timeout=90)
    assert not list(store.rglob("*.zr"))
    manifest_file, = store.glob("*/manifest")
    assert "retained " in manifest_file.read_text()
    lib, = store.rglob("libc1-*.rlib")
    original = lib.read_bytes()
    (root / "target").rename(root / "prepared")
    replace("{ 16 }", "{ 17 }")
    _, local = build("prepared body", 225, True)
    assert local[2] != lib.stat().st_ino
    assert any(p.stat().st_ino == local[2] for p in (root / "target").rglob("*.zr"))
    (root / "target").rename(root / "used")
    replace("pub const NUMBER: u32 = 41", "pub const NUMBER: u32 = 42")
    build("prepared API", 226)
    assert lib.read_bytes() == original


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compact", action="store_true")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory() as place:
        workspace(Path(place).resolve(), args.compact)
