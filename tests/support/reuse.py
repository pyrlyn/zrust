"""Exercise the installed shim, Cargo's real command lines and the native launcher."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

DRIVER = Path(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/zrust").resolve()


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
    low.write_text("""fn hidden() -> u32 { 10 }
pub fn value() -> u32 { hidden() }
pub fn generic<T>() -> u32 { 20 }
#[inline] pub fn inline() -> u32 { 30 }
pub const NUMBER: u32 = 40;
""")
    mid.write_text("""fn unused_warning() {}
pub fn answer() -> u64 {
    c0::value() as u64 + (c0::generic::<u8>() + c0::inline() + c0::NUMBER) as u64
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
    mid.write_text(mid.read_text().replace("as u64\n", "as u64 + 1\n"))
    build("incremental", 103, "c1 app", "SourceChanged")
    for scenario, old, new, answer in (
        ("API", "-> u32 { hidden() }", "-> u64 { hidden() as u64 + 1 }", 104),
        ("generic", "20", "21", 105),
        ("inline", "30", "31", 106),
        ("constant", "40", "41", 107),
    ):
        low.write_text(low.read_text().replace(old, new))
        build(scenario, answer, all_units, "DependencyChanged")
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
    build("search path", 114, "build_script_build c1 app", "zrust-reuse c1 Unsupported")
    (root / "c1/native.txt").write_text("2")
    # Cargo passes the path on to the program too, which takes the library in as well.
    build("native input", 114, "c1 app", "zrust-reuse c1 Unsupported")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as place:
        root = Path(place).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST"))}
        env.update(CARGO_HOME=str(root / "home"), CARGO_INCREMENTAL="1", CARGO_NET_OFFLINE="true",
                   ZRUST_BACKEND_AUDIT="1", CARGO_TARGET_DIR=str(root / "target"))
        publication(root, env)
        workspace(root, env)
