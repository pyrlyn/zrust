"""Exercise the installed shim, Cargo's real command lines and the native launcher."""
import os
from pathlib import Path
import subprocess
import tempfile

DRIVER = Path("zig-out/bin/zrust").resolve()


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


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as place:
        root = Path(place).resolve()
        env = {k: v for k, v in os.environ.items() if not k.startswith(("ZRUST_", "CARGO_", "RUST"))}
        env.update(CARGO_HOME=str(root / "home"), CARGO_INCREMENTAL="1", CARGO_NET_OFFLINE="true",
                   ZRUST_BACKEND_AUDIT="1", CARGO_TARGET_DIR=str(root / "target"))
        publication(root, env)
