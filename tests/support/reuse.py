"""Exercise the installed shim, Cargo's real command lines and the native launcher."""
import argparse
import os
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("driver", nargs="?", type=Path, default=Path("zig-out/bin/zrust"))
parser.add_argument("--adaptive", action="store_true")
args = parser.parse_args()
DRIVER = args.driver.resolve()


def publication(root, env):
    out = root / "debug/deps"
    out.mkdir(parents=True)
    (root / "low.rs").write_text("pub fn low() -> u32 { 11 }\n")
    cmd = [DRIVER.with_name("zrust-rustc"), "--crate-name", "low", "--crate-type", "lib", "low.rs",
           "--out-dir", out, "--emit=dep-info,metadata,link", "-Zembed-metadata=no",
           "--error-format=json", "--json=artifacts"]
    env = env | dict(CARGO_PKG_NAME="low", ZRUST_BACKEND="zjit-debug")
    failed = subprocess.run(cmd, cwd=root, env=env | dict(ZRUST_TEST_FAIL_RMETA="1"), capture_output=True)
    assert failed.returncode == 1 and b"cannot publish metadata hash" in failed.stderr, failed.stderr
    assert b'"emit":"metadata"' not in failed.stderr and not (out / "liblow.rlib").exists()
    print("second write failed before Cargo notification")
    ok = subprocess.run(cmd, cwd=root, env=env, capture_output=True)
    assert ok.returncode == 0 and b'"emit":"metadata"' in ok.stderr, ok.stderr
    assert (out / "liblow.rmeta").read_bytes()[24:40] in (out / "liblow.rlib").read_bytes()


def workspace(root, env):
    sys.path.insert(0, str(Path("scripts").resolve()))
    import backend_audit
    from bench_growth import manifest
    from bench_reuse import counter
    log = root / "live"
    real = subprocess.check_output(["rustup", "which", "rustc"], text=True).strip()
    wrapper = counter(root, real)
    env.update(ZRUST_REUSE_VERBOSE="1", ZRUST_RUSTC=str(wrapper), ZRUST_CARGO_SETS=str(root / "sets"))
    (root / "Cargo.toml").write_text('[workspace]\nmembers=["c0","c1","app"]\nresolver="2"\n')
    for package, uses in (("c0", []), ("c1", [0]), ("app", [1])):
        (root / package / "src").mkdir(parents=True)
        (root / package / "Cargo.toml").write_text(manifest(package, uses))
    low = root / "c0/src/lib.rs"
    mid = root / "c1/src/lib.rs"
    manifest_path = root / "c0/Cargo.toml"
    manifest_path.write_text(manifest_path.read_text() + "\n[features]\nextra = []\n")
    low.write_text("""fn hidden() -> u32 { 10 }
pub fn value() -> u32 { hidden() }
pub fn generic<T>() -> u32 { 20 }
#[inline] pub fn inline() -> u32 { 30 }
pub const NUMBER: u32 = 40;
pub const fn fixed() -> u32 { 0 }
#[macro_export] macro_rules! bonus { () => { 0u32 } }
pub const EXTRA: u32 = cfg!(feature="extra") as u32;
""")
    mid.write_text("""fn unused_warning() {}
pub fn answer() -> u64 {
    let add = c0::fixed() + c0::bonus!() + c0::EXTRA;
    c0::value() as u64 + (add + c0::generic::<u8>() + c0::inline() + c0::NUMBER) as u64
}
""")
    (root / "app/src/main.rs").write_text('fn main() { println!("{}", c1::answer()); }\n')

    def build(scenario, expected, runs, reason="", prepare=False, absent=None):
        log.write_text("")
        cmd = [DRIVER, "cargo", "prepare" if prepare else "build", "-p", "app"]
        result = subprocess.run(cmd, cwd=root, env=env, capture_output=True, text=True, timeout=90)
        errors = result.stderr
        assert result.returncode == 0, errors
        assert reason in errors, errors
        assert absent is None or absent not in errors, errors
        assert "unused_warning" in errors, errors
        actual = log.read_text().splitlines()
        assert actual == runs.split(), (actual, errors)
        binary, = (root / "target").glob("zrust-*/aarch64-apple-darwin/debug/app")
        answer = subprocess.check_output([binary], text=True).strip()
        assert answer == str(expected), (answer, errors)
        audit = backend_audit.read(errors.splitlines())
        assert audit and all(map(backend_audit.native_invocation, audit)), errors
        print(scenario, answer, "rustc", *actual, *reason.split(), flush=True)

    all_units = "c0 c1 app"
    build("prepare", 100, all_units, prepare=True)
    # A set keeps each output of a record once and makes its second name again: "prepared body" below hits from it.
    assert not list((root / "sets").rglob("*.zr")), "the set keeps outputs twice"
    low.write_text(low.read_text().replace("10", "11"))
    build("body", 101, "c0", "zrust-reuse app hit")
    # Restored files keep the times of the build that made them. `zrust cargo` has Cargo compare contents, so nothing
    # runs again; Cargo only shows the messages it kept.
    build("no-op", 101, "")
    shutil.rmtree(root / "target")
    low.write_text(low.read_text().replace("11", "12"))
    build("prepared body", 102, "c0 app", "zrust-reuse c1 hit")
    # The file grows, which the metadata of c1 says, and nothing that app reads changes.
    mid.write_text(mid.read_text().replace("as u64\n", "as u64 + 1\n"))
    build("incremental", 103, "c1", "zrust-reuse app hit")
    for scenario, old, new, answer in (
        ("API", "-> u32 { hidden() }", "-> u64 { hidden() as u64 + 1 }", 104),
        ("generic", "20", "21", 105),
        ("inline", "30", "31", 106),
        ("constant", "40", "41", 107),
    ):
        low.write_text(low.read_text().replace(old, new))
        build(scenario, answer, all_units, "DependencyChanged")
    saved = low.read_text()
    for name, old, new in (("const fn", "u32 { 0 }", "u32 { 1 }"), ("macro", "0u32", "1u32")):
        low.write_text(saved.replace(old, new))
        build(name, 108, all_units, "DependencyChanged")
    low.write_text(saved)
    build("original definitions", 107, all_units, "DependencyChanged")
    env["ZRUST_REUSE_INPUT"] = "different"
    low.write_text(low.read_text().replace("12", "13"))
    build("environment", 108, all_units, "EnvironmentChanged")
    # A valid T52 table with the same interface but a different monomorphization.
    low.write_text(low.read_text() + "pub fn instance() -> u32 { generic::<u8>() }\n")
    build("instantiate", 108, all_units, "DependencyChanged")
    meta, = (root / "target").rglob("libc0-*.rmeta")
    before = meta.read_bytes()[24:40]
    generics = meta.with_suffix(".zrgenerics").read_bytes()
    low.write_text(low.read_text().replace("generic::<u8>()", "generic::<i8>()").replace("13", "14"))
    build("T52", 109, all_units, "DependencyChanged")
    assert before == meta.read_bytes()[24:40]
    assert generics != meta.with_suffix(".zrgenerics").read_bytes()
    # Break an actual saved file without modifying the successfully installed one.
    blob = next((root / "target").glob("*/aarch*/debug/build/c1/*/zrust-reuse/*.zr"))
    blob.unlink()
    blob.write_bytes(b"incomplete")
    low.write_text(low.read_text().replace("14", "15"))
    build("damaged", 110, "c0 c1", "DamagedOutput")
    wrapper.write_text(wrapper.read_text() + "# new compiler wrapper\n")
    low.write_text(low.read_text().replace("15", "16"))
    build("tool", 111, all_units, "EnvironmentChanged")
    low.write_text(low.read_text().replace("16", "17"))
    log.write_text("")
    failed = subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, timeout=90,
                            env=env | dict(ZRUST_TEST_FAIL_RMETA="1"), capture_output=True)
    assert failed.returncode and b"cannot publish metadata hash" in failed.stderr, failed.stderr
    assert log.read_text().splitlines() == ["c0"], failed.stderr
    assert not (meta.parent / "zrust-interface").exists()
    build("retry", 112, "c0", "zrust-reuse c1 hit")
    low.write_text("\n" + low.read_text().replace("17", "18"))
    build("moved lines", 113, all_units, "DependencyChanged")
    env["RUSTFLAGS"] = "--cfg t55_flags"
    low.write_text(low.read_text().replace("18", "19"))
    # New flags give each unit a new directory of Cargo's, where nothing was kept.
    build("flags", 114, all_units, "zrust-reuse c1 NoRecord")
    mid_manifest = root / "c1/Cargo.toml"
    original = mid_manifest.read_text()
    mid_manifest.write_text(original.replace('path = "../c0"', 'path = "../c0", features = ["extra"]'))
    build("feature on", 115, all_units)
    # A search path a build script prints can hold a native library the archive takes in, and the inputs say nothing
    # of its contents: such a crate is compiled.
    (root / "c1/build.rs").write_text("""fn main() {
    let out = std::env::var("OUT_DIR").unwrap();
    std::fs::write(format!("{out}/native.txt"), std::fs::read("native.txt").unwrap()).unwrap();
    println!("cargo:rerun-if-changed=native.txt");
    println!("cargo:rustc-link-search={out}");
}
""")
    (root / "c1/native.txt").write_text("1")
    build("search path", 115, "build_script_build c1 app", "zrust-reuse c1 Unsupported")
    (root / "c1/native.txt").write_text("2")
    # Cargo passes the path on to the program too, which takes the library in as well.
    build("native input", 115, "c1 app", "zrust-reuse c1 Unsupported")


def positions(root, env):
    """T71: an edit that only moves lines keeps the crate hash, unless something above keeps those lines."""
    sys.path.insert(0, str(Path("scripts").resolve()))
    from bench_growth import manifest
    from bench_reuse import counter
    root.mkdir()
    log = root / "live"
    real = subprocess.check_output(["rustup", "which", "rustc"], text=True).strip()
    env.update(ZRUST_REUSE_VERBOSE="1", ZRUST_RUSTC=str(counter(root, real)), CARGO_TARGET_DIR=str(root / "target"))
    (root / "Cargo.toml").write_text('[workspace]\nmembers=["c0","c1","app"]\nresolver="2"\n')
    for package, uses in (("c0", []), ("c1", [0]), ("app", [1])):
        (root / package / "src").mkdir(parents=True)
        (root / package / "Cargo.toml").write_text(manifest(package, uses))
    low = root / "c0/src/lib.rs"
    mid = root / "c1/src/lib.rs"
    # What crates above copy comes first, a private body last.
    low.write_text("""pub fn generic<T>() -> u32 { 20 }
#[inline] pub fn inline() -> u32 { 30 }
#[macro_export] macro_rules! bonus { () => { 0u32 } }
pub fn value() -> u32 { below() }
fn below() -> u32 {
    10
}
""")
    mid.write_text("pub fn answer() -> u64 { (c0::value() + c0::generic::<u8>() + c0::inline() + c0::bonus!()) as u64 }\n")
    (root / "app/src/main.rs").write_text('fn main() { println!("{}", c1::answer()); }\n')

    def build(scenario, expected, runs, reason=""):
        log.write_text("")
        result = subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, env=env, capture_output=True,
                                text=True, timeout=90)
        assert result.returncode == 0, result.stderr
        assert reason in result.stderr, result.stderr
        actual = log.read_text().splitlines()
        assert actual == runs.split(), (actual, result.stderr)
        binary, = (root / "target").glob("zrust-*/aarch64-apple-darwin/debug/app")
        answer = subprocess.check_output([binary], text=True).strip()
        assert answer == str(expected), (answer, result.stderr)
        print(scenario, answer, "rustc", *actual, *reason.split(), flush=True)

    def outputs(crate, target="target"):
        found = {}
        for path in (root / target).glob(f"zrust-*/aarch64-apple-darwin/debug/build/{crate}/*/out/lib{crate}*"):
            if path.suffix in (".rmeta", ".rlib", ".zrgenerics", ".zrleaks"):
                found[path.suffix] = path.read_bytes()
        assert set(found) == {".rmeta", ".rlib", ".zrgenerics", ".zrleaks"}, found.keys()
        return found

    build("lines: first build", 60, "c0 c1 app")
    assert outputs("c0")[".zrleaks"] == b"" and outputs("c1")[".zrleaks"] == b""
    low.write_text(low.read_text().replace("    10\n", "\n    10\n"))
    build("lines: blank line in a private body", 60, "c0", "zrust-reuse c1 hit")
    low.write_text(low.read_text().replace("\n    10\n", "    let ten = 10;\n    ten + 1\n"))
    build("lines: added line in a private body", 61, "c0", "zrust-reuse c1 hit")
    # What was restored is what a compilation against the new crate below makes.
    restored = outputs("c1")
    subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, env=env | dict(CARGO_TARGET_DIR=str(root / "fresh")),
                   check=True, capture_output=True, timeout=90)
    fresh = outputs("c1", "fresh")
    for suffix in restored:
        # rustc names each invocation's objects with a random part, so two fresh compiles differ there too.
        restored[suffix], fresh[suffix] = (re.sub(rb"\.[0-9a-z]{7}\.rcgu\.o", b".rcgu.o", data)
                                           for data in (restored[suffix], fresh[suffix]))
        assert restored[suffix] == fresh[suffix], f"restored {suffix} differs from a fresh compile"
    print("lines: restored outputs are those of a fresh compile", flush=True)
    low.write_text("\n" + low.read_text())
    build("lines: line above a generic function", 61, "c0 c1 app", "DependencyChanged")
    # A glob re-export keeps the names of c0 with their spans: c1 must compare c0's metadata by its bytes.
    mid.write_text(mid.read_text() + "pub use c0::*;\n")
    build("lines: glob re-export", 61, "c1 app")
    assert outputs("c1")[".zrleaks"].strip().endswith(b".rmeta"), outputs("c1")[".zrleaks"]
    low.write_text(low.read_text().replace("ten + 1", "ten + 2"))
    build("lines: body edit below a re-exporting crate", 62, "c0 c1", "zrust-reuse c1 PositionsChanged")


def archives(root, env):
    """A launcher must check every archive even when its interface is unchanged."""
    import bench_growth
    from bench_layout import metadata
    from bench_lsp import TARGET
    from bench_reuse import counter

    bench_growth.generate(root, "wide", 12)
    uses = bench_growth.dependencies("wide", 12)
    live = root / "live"
    real = subprocess.check_output(["rustup", "which", "rustc"], text=True).strip()
    env.update(CARGO_TARGET_DIR=str(root / "target"), ZRUST_RUSTC=str(counter(root, real)),
               ZRUST_REUSE_VERBOSE="1")

    def build(salt, runs, reason):
        live.write_text("")
        (root / "c0/src/lib.rs").write_text(bench_growth.library(0, [], salt))
        built = subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, env=env,
                               capture_output=True, text=True, timeout=90)
        actual = live.read_text().splitlines()
        assert built.returncode == 0 and f"zrust-reuse app {reason}" in built.stderr, built.stderr
        assert sorted(actual) == sorted(runs), (actual, built.stderr)
        target, = (root / "target").glob("zrust-*")
        answer = subprocess.check_output([target / TARGET / "debug/app"], text=True)
        assert answer == bench_growth.answer(uses, salt, "m0"), answer
        for name in ("c0", "c1", "c11"):
            metadata(target, name)
        print("launcher", salt, reason, len(actual), "compilations", flush=True)
        return target

    build(1000, [f"c{i}" for i in range(12)] + ["app"], "NoRecord")
    target = build(1001, ["c0"], "hit")
    # c1 is fresh on a c0 edit. Change just an ar timestamp, leaving a readable
    # archive with the same metadata and length, without modifying its saved link.
    path, = target.glob("aarch*/debug/build/c1/*/out/libc1-*.rlib")
    data = path.read_bytes()
    assert data.startswith(b"!<arch>\n")
    path.unlink()
    path.write_bytes(data[:24] + (b"1" if data[24:25] != b"1" else b"2") + data[25:])
    build(1002, ["c0", "app"], "ArchiveMismatch")
    path.write_bytes(data)
    build(1003, ["c0"], "hit")


def layout(root, env):
    import bench_growth
    from bench_layout import metadata
    from bench_lsp import TARGET

    uses = bench_growth.dependencies("deep", 2)
    bench_growth.generate(root, "deep", 2)
    live = root / "cgus"
    env.update(ZRUST_CACHE_VERBOSE=str(live), CARGO_TARGET_DIR=str(root / "target"))

    def build(salt, size, adaptive=True, explicit=None):
        source = bench_growth.library(1, [0], salt)
        assert len(source) < size
        (root / "c1/src/lib.rs").write_text(source.ljust(size))
        live.write_text("")
        active = dict(env)
        if adaptive:
            active["ZRUST_REUSE_COMPACT"] = "adaptive"
        if explicit:
            active["RUSTFLAGS"] = f"-Ccodegen-units={explicit}"
        result = subprocess.run([DRIVER, "cargo", "build", "-p", "app"], cwd=root, env=active,
                                capture_output=True, text=True, timeout=90)
        assert result.returncode == 0, result.stderr
        units = dict(re.findall(r"^zrust: (\w+): reused \d+ of (\d+) codegen units", live.read_text(), re.M))
        return int(units["c1"])

    def verify(target, salt):
        metadata(target, "c1")
        result = subprocess.check_output([target / TARGET / "debug/app"], text=True)
        assert result == bench_growth.answer(uses, 1000, "m0", overrides={1: salt}), result

    limit = 32 * 1024
    ordinary = build(1000, limit, adaptive=False)
    assert ordinary > 4
    first, = (root / "target").glob("zrust-*")
    verify(first, 1000)
    assert build(1000, limit) == 4
    second, = set((root / "target").glob("zrust-*")) - {first}
    verify(second, 1000)
    assert build(1001, limit + 1) == ordinary
    verify(second, 1001)
    assert build(1002, limit) == 4
    verify(second, 1002)
    assert build(1003, limit, explicit=8) == 8
    verify(second, 1003)
    print("separate targets, layout transitions", ordinary, 4, ordinary, 4, "explicit", 8)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as place:
        root = Path(place).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST"))}
        env.update(CARGO_HOME=str(root / "home"), CARGO_INCREMENTAL="1", CARGO_NET_OFFLINE="true",
                   ZRUST_BACKEND_AUDIT="1", CARGO_TARGET_DIR=str(root / "target"))
        publication(root, env)
        if args.adaptive:
            env["ZRUST_REUSE_COMPACT"] = "adaptive"
        workspace(root, env.copy())
        positions(root / "positions", env.copy())
        archives(root / "archives", env.copy())
        if args.adaptive:
            del env["ZRUST_REUSE_COMPACT"]
            layout(root / "boundary", env)
