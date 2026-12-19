#!/usr/bin/env python3
"""End-to-end correctness and invalidation suite for strict debug crate reuse (src/cargo_reuse.zig).

Verifies:
  1. Regular (non-generic, non-#[inline], non-const) body edits reuse dependent libraries and
     JIT launcher binaries while producing the actual new runtime output and keeping
     `.rmeta` / `.rlib` embedded `lib.rmeta` crate hashes identical.
  2. Fail-closed invalidation on every unsound edit class:
     - public API / signature change
     - generic function body edit
     - #[inline] and #[inline(always)] body edit
     - const fn body edit
     - pub const value edit
     - macro_rules! macro edit
     - proc-macro crate edit
     - Cargo feature toggle
     - toolchain / ZRUST_REUSE_TOOLS change
     - T52 .zrgenerics list change with identical .rmeta interface hash
     - damaged reuse blob and ZRUST_REUSE=0 opt-out
  3. Prepared Cargo sets exclude zrust-reuse/ and zrust-compile.lock (zero store bloat).
"""

from __future__ import annotations

import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

RMETA_MAGIC = b"rust\x00\x00\x00\x0c"
HASH_OFFSET = 24
HASH_LEN = 16


def read_rmeta_id(path: Path) -> bytes:
    data = path.read_bytes()
    assert len(data) >= HASH_OFFSET + HASH_LEN, f"short rmeta: {path}"
    assert data[:8] == RMETA_MAGIC, f"bad rmeta magic in {path}: {data[:8]!r}"
    return data[HASH_OFFSET : HASH_OFFSET + HASH_LEN]


def read_rlib_embedded_rmeta_id(path: Path) -> bytes:
    import struct

    data = path.read_bytes()
    assert data[:8] == b"!<arch>\n", f"bad ar magic in {path}"
    pos = 8
    while pos + 60 <= len(data):
        hdr = data[pos : pos + 60]
        assert hdr[58:60] == b"`\n", f"bad ar member header at {pos} in {path}"
        raw_name = hdr[:16].rstrip(b" ")
        size = int(hdr[48:58].strip())
        payload = pos + 60
        is_rmeta = False
        extra = 0
        if raw_name.startswith(b"#1/"):
            nlen = int(raw_name[3:])
            name = data[payload : payload + nlen].rstrip(b"\x00/")
            is_rmeta = name == b"lib.rmeta"
            extra = nlen
        else:
            is_rmeta = raw_name.rstrip(b"/") == b"lib.rmeta"
        if is_rmeta:
            blob = data[payload + extra : payload + size]
            if blob[:8] == RMETA_MAGIC:
                return blob[HASH_OFFSET : HASH_OFFSET + HASH_LEN]
            # Mach-O 64-bit object wrapping `.rustc` section
            if len(blob) >= 32 and struct.unpack_from("<I", blob, 0)[0] == 0xFEEDFACF:
                ncmds = struct.unpack_from("<I", blob, 16)[0]
                off = 32
                for _ in range(ncmds):
                    cmd, cmdsize = struct.unpack_from("<II", blob, off)
                    if cmd == 0x19:  # LC_SEGMENT_64
                        nsects = struct.unpack_from("<I", blob, off + 64)[0]
                        for si in range(nsects):
                            soff = off + 72 + si * 80
                            sname = blob[soff : soff + 16].split(b"\x00", 1)[0]
                            if sname in (b".rmeta", b".rustc"):
                                sec_size, sec_off = struct.unpack_from("<QI", blob, soff + 40)
                                meta = blob[sec_off : sec_off + sec_size]
                                assert meta[:8] == RMETA_MAGIC, f"bad .rustc meta magic in {path}"
                                return meta[HASH_OFFSET : HASH_OFFSET + HASH_LEN]
                    off += cmdsize
            raise AssertionError(f"unsupported lib.rmeta payload in {path}: {blob[:16]!r}")
        pos = payload + size + (size & 1)
    raise AssertionError(f"lib.rmeta member not found in {path}")


def find_unit_artifact(target_root: Path, crate_name: str, ext: str) -> Path:
    matches = list(target_root.rglob(f"lib{crate_name}-*.{ext}"))
    if not matches:
        matches = list(target_root.rglob(f"lib{crate_name}.{ext}"))
    assert len(matches) == 1, f"expected 1 lib{crate_name}*.{ext} under {target_root}, found {matches}"
    return matches[0]


def verify_rmeta_rlib_consistent(target_root: Path, crate_name: str) -> bytes:
    rmeta = find_unit_artifact(target_root, crate_name, "rmeta")
    rlib = find_unit_artifact(target_root, crate_name, "rlib")
    id_meta = read_rmeta_id(rmeta)
    id_rlib = read_rlib_embedded_rmeta_id(rlib)
    assert id_meta == id_rlib, (
        f".rmeta / .rlib crate hash mismatch for {crate_name}: "
        f"rmeta={id_meta.hex()} vs rlib={id_rlib.hex()}"
    )
    return id_meta


def make_rustc_counter(tmp: Path, real_rustc: str) -> tuple[Path, Path]:
    log = tmp / "live-rustc.log"
    wrapper = tmp / "count-rustc.sh"
    wrapper.write_text(
        "#!/bin/sh\n"
        'crate=""\n'
        'prev=""\n'
        'for arg in "$@"; do\n'
        '  if [ "$prev" = "--crate-name" ]; then crate="$arg"; break; fi\n'
        '  case "$arg" in --crate-name=*) crate="${arg#--crate-name=}"; break ;; esac\n'
        '  prev="$arg"\n'
        'done\n'
        f'if [ -n "$crate" ]; then printf "%s\\n" "$crate" >> "{log}"; fi\n'
        f'exec "{real_rustc}" "$@"\n'
    )
    wrapper.chmod(wrapper.stat().st_mode | stat.S_IXUSR)
    return wrapper, log


def read_live_crates(log: Path) -> list[str]:
    if not log.exists():
        return []
    return [line.strip() for line in log.read_text().splitlines() if line.strip()]


def build_workspace(
    zrust: Path,
    ws: Path,
    target_dir: Path,
    wrapper: Path,
    log: Path,
    extra_args: list[str] | None = None,
    extra_env: dict[str, str] | None = None,
    expect_ok: bool = True,
) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    if log.exists():
        log.unlink()
    env = os.environ.copy()
    env["CARGO_TARGET_DIR"] = str(target_dir)
    env["ZRUST_RUSTC"] = str(wrapper)
    env["ZRUST_REUSE"] = "1"
    env["ZRUST_REUSE_VERBOSE"] = "1"
    if extra_env:
        env.update(extra_env)
    cmd = [str(zrust), "cargo", "build", *(extra_args or [])]
    proc = subprocess.run(cmd, cwd=ws, env=env, text=True, capture_output=True)
    if expect_ok and proc.returncode != 0:
        raise AssertionError(f"build failed ({proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    return proc, read_live_crates(log)


def run_bin(target_dir: Path, bin_name: str) -> str:
    bins = [p for p in target_dir.rglob(bin_name) if p.is_file() and p.parent.name == "debug"]
    assert len(bins) == 1, f"expected 1 binary {bin_name} under {target_dir}, found {bins}"
    proc = subprocess.run([str(bins[0])], text=True, capture_output=True, check=True)
    return proc.stdout.strip()


def write_workspace(ws: Path) -> None:
    (ws / "Cargo.toml").write_text(
        '[workspace]\n'
        'members = ["pm", "leaf", "mid", "top", "app", "app_direct"]\n'
        'resolver = "2"\n'
    )

    # Proc macro crate
    (ws / "pm/src").mkdir(parents=True)
    (ws / "pm/Cargo.toml").write_text(
        '[package]\nname = "pm"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[lib]\nproc-macro = true\n'
    )
    (ws / "pm/src/lib.rs").write_text(
        'extern crate proc_macro;\n'
        'use proc_macro::TokenStream;\n'
        '#[proc_macro]\n'
        'pub fn pm_val(_input: TokenStream) -> TokenStream {\n'
        '    "700".parse().unwrap()\n'
        '}\n'
    )

    # Leaf crate
    (ws / "leaf/src").mkdir(parents=True)
    (ws / "leaf/Cargo.toml").write_text(
        '[package]\nname = "leaf"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[features]\nextra = []\n'
    )
    (ws / "leaf/src/lib.rs").write_text(
        'pub const MAGIC: i32 = 42;\n'
        '\n'
        '#[macro_export]\n'
        'macro_rules! leaf_macro {\n'
        '    () => { 111 };\n'
        '}\n'
        '\n'
        'pub const fn const_calc(x: i32) -> i32 {\n'
        '    x + 5\n'
        '}\n'
        '\n'
        '#[inline]\n'
        'pub fn inlined_val() -> i32 {\n'
        '    10\n'
        '}\n'
        '\n'
        '#[inline(always)]\n'
        'pub fn always_inlined() -> i32 {\n'
        '    30\n'
        '}\n'
        '\n'
        'pub fn generic_add<T: From<u8> + core::ops::Add<Output = T>>(x: T) -> T {\n'
        '    x + T::from(1)\n'
        '}\n'
        '\n'
        '#[cfg(feature = "extra")]\n'
        'pub fn feat_val() -> i32 { 9 }\n'
        '#[cfg(not(feature = "extra"))]\n'
        'pub fn feat_val() -> i32 { 0 }\n'
        '\n'
        'fn private_helper() -> i32 {\n'
        '    100\n'
        '}\n'
        '\n'
        'pub fn regular_val() -> i32 {\n'
        '    let _ = 0u32;                  \n'
        '    private_helper()\n'
        '}\n'
    )

    # Mid crate (depends on leaf and pm)
    (ws / "mid/src").mkdir(parents=True)
    (ws / "mid/Cargo.toml").write_text(
        '[package]\nname = "mid"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[dependencies]\nleaf = { path = "../leaf" }\npm = { path = "../pm" }\n'
    )
    (ws / "mid/src/lib.rs").write_text(
        'const FROM_CONST_FN: i32 = leaf::const_calc(10);\n'
        'pub fn summary() -> String {\n'
        '    format!(\n'
        '        "reg={} gen={} inl={} alw={} cfn={} cst={} mac={} pm={} feat={}",\n'
        '        leaf::regular_val(),\n'
        '        leaf::generic_add::<u32>(10),\n'
        '        leaf::inlined_val(),\n'
        '        leaf::always_inlined(),\n'
        '        FROM_CONST_FN,\n'
        '        leaf::MAGIC,\n'
        '        leaf::leaf_macro!(),\n'
        '        pm::pm_val!(),\n'
        '        leaf::feat_val(),\n'
        '    )\n'
        '}\n'
    )

    # Top crate (depends on mid only)
    (ws / "top/src").mkdir(parents=True)
    (ws / "top/Cargo.toml").write_text(
        '[package]\nname = "top"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[dependencies]\nmid = { path = "../mid" }\n'
    )
    (ws / "top/src/lib.rs").write_text(
        'pub fn report() -> String { mid::summary() }\n'
    )

    # App binary (transitive dep on leaf via top -> mid -> leaf)
    (ws / "app/src").mkdir(parents=True)
    (ws / "app/Cargo.toml").write_text(
        '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[dependencies]\ntop = { path = "../top" }\n'
    )
    (ws / "app/src/main.rs").write_text(
        'fn main() { println!("{}", top::report()); }\n'
    )

    # Direct binary (direct dep on leaf)
    (ws / "app_direct/src").mkdir(parents=True)
    (ws / "app_direct/Cargo.toml").write_text(
        '[package]\nname = "app_direct"\nversion = "0.1.0"\nedition = "2021"\n\n'
        '[dependencies]\nleaf = { path = "../leaf" }\n'
    )
    (ws / "app_direct/src/main.rs").write_text(
        'fn main() { println!("direct={}", leaf::regular_val()); }\n'
    )


def replace_exact(path: Path, old: str, new: str) -> None:
    text = path.read_text()
    assert old in text, f"missing expected snippet in {path}: {old!r}"
    path.write_text(text.replace(old, new, 1))


def main() -> int:
    if len(sys.argv) < 2:
        print("usage: reuse.py <path-to-zrust>", file=sys.stderr)
        return 2
    zrust = Path(sys.argv[1]).resolve()
    real_rustc = subprocess.check_output(
        ["rustup", "which", "rustc"],
        text=True,
        cwd=zrust.parent.parent.parent,
    ).strip()

    with tempfile.TemporaryDirectory(prefix="zrust-reuse-test-") as td:
        tmp = Path(td)
        ws = tmp / "ws"
        ws.mkdir()
        target_dir = tmp / "target"
        write_workspace(ws)
        wrapper, log = make_rustc_counter(tmp, real_rustc)

        # 1. Cold build
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("pm", "leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"cold build missing {name}: {live}"
        out = run_bin(target_dir, "app")
        assert out == "reg=100 gen=11 inl=10 alw=30 cfn=15 cst=42 mac=111 pm=700 feat=0", out
        assert run_bin(target_dir, "app_direct") == "direct=100"

        leaf_hash_0 = verify_rmeta_rlib_consistent(target_dir, "leaf")
        verify_rmeta_rlib_consistent(target_dir, "mid")
        verify_rmeta_rlib_consistent(target_dir, "top")

        # Leaf crate (0 crate externs) should NOT waste disk/time creating zrust-reuse/.
        leaf_rmeta = find_unit_artifact(target_dir, "leaf", "rmeta")
        assert not (leaf_rmeta.parent.parent / "zrust-reuse").exists(), "leaf crate should not save zrust-reuse"
        mid_rmeta = find_unit_artifact(target_dir, "mid", "rmeta")
        assert (mid_rmeta.parent.parent / "zrust-reuse").is_dir(), "mid crate should save zrust-reuse"

        # 2. Regular function body edit -> ONLY leaf compiles, dependents reused, NEW output!
        leaf_rs = ws / "leaf/src/lib.rs"
        replace_exact(leaf_rs, "    100\n", "    200\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        assert live == ["leaf"], f"expected only leaf to compile on body edit, got {live}"
        leaf_hash_1 = verify_rmeta_rlib_consistent(target_dir, "leaf")
        assert leaf_hash_1 == leaf_hash_0, "interface hash should stay identical on regular body edit"
        assert run_bin(target_dir, "app") == "reg=200 gen=11 inl=10 alw=30 cfn=15 cst=42 mac=111 pm=700 feat=0"
        assert run_bin(target_dir, "app_direct") == "direct=200"

        # Second consecutive body edit & no-op
        replace_exact(leaf_rs, "    200\n", "    300\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        assert live == ["leaf"], f"expected only leaf on second body edit, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=11 inl=10 alw=30 cfn=15 cst=42 mac=111 pm=700 feat=0"
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        assert live == [], f"expected 0 live rustc on noop, got {live}"

        # 3. Invalidation: Public API addition (without touching dependents)
        replace_exact(leaf_rs, "    300\n}\n", "    300\n}\npub fn added_api() -> i32 { 1 }\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"API edit must rebuild {name}, got {live}"
        leaf_hash_api = verify_rmeta_rlib_consistent(target_dir, "leaf")
        assert leaf_hash_api != leaf_hash_0, "API edit must change interface hash"

        # 4. Invalidation: Generic function body edit
        replace_exact(leaf_rs, "    x + T::from(1)\n", "    x + T::from(2)\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"generic body edit must rebuild {name}, got {live}"
        verify_rmeta_rlib_consistent(target_dir, "leaf")
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=10 alw=30 cfn=15 cst=42 mac=111 pm=700 feat=0"

        # 5. Invalidation: #[inline] body edit
        replace_exact(leaf_rs, "    10\n", "    20\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"#[inline] edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=30 cfn=15 cst=42 mac=111 pm=700 feat=0"

        # 6. Invalidation: #[inline(always)] body edit
        replace_exact(leaf_rs, "    30\n", "    40\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"#[inline(always)] edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=15 cst=42 mac=111 pm=700 feat=0"

        # 7. Invalidation: const fn body edit
        replace_exact(leaf_rs, "    x + 5\n", "    x + 6\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"const fn edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=42 mac=111 pm=700 feat=0"

        # 8. Invalidation: pub const value edit
        replace_exact(leaf_rs, "pub const MAGIC: i32 = 42;\n", "pub const MAGIC: i32 = 99;\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"pub const edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=111 pm=700 feat=0"

        # 9. Invalidation: macro_rules! edit
        replace_exact(leaf_rs, "    () => { 111 };\n", "    () => { 222 };\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"macro_rules! edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=700 feat=0"

        # 10. Invalidation: proc-macro edit
        pm_rs = ws / "pm/src/lib.rs"
        replace_exact(pm_rs, '"700"', '"800"')
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        for name in ("pm", "mid", "top", "app"):
            assert name in live, f"proc-macro edit must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=0"

        # 11. Invalidation: T52 .zrgenerics change with IDENTICAL .rmeta interface hash
        hash_before_t52 = verify_rmeta_rlib_consistent(target_dir, "leaf")
        gen_before = find_unit_artifact(target_dir, "leaf", "zrgenerics").read_bytes()
        replace_exact(leaf_rs, "    let _ = 0u32;                  \n", "    let _ = generic_add::<u32>(0); \n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        hash_after_t52 = verify_rmeta_rlib_consistent(target_dir, "leaf")
        gen_after = find_unit_artifact(target_dir, "leaf", "zrgenerics").read_bytes()
        assert hash_after_t52 == hash_before_t52, "expected identical interface hash for T52 generics-only change"
        assert gen_after != gen_before, "expected .zrgenerics bytes to change"
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"T52 .zrgenerics change must rebuild {name}, got {live}"

        # 12. Invalidation: Cargo feature toggle
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log, extra_args=["--features", "leaf/extra"])
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"feature toggle must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=9"
        # Switch back to default features
        _, _ = build_workspace(zrust, ws, target_dir, wrapper, log)
        assert run_bin(target_dir, "app") == "reg=300 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=0"

        # 13. Invalidation: toolchain / ZRUST_REUSE_TOOLS change
        replace_exact(leaf_rs, "    300\n", "    400\n")
        _, live = build_workspace(
            zrust, ws, target_dir, wrapper, log, extra_env={"ZRUST_REUSE_TOOLS": "different-toolchain-stamp"}
        )
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live, f"toolchain stamp change must rebuild {name}, got {live}"
        assert run_bin(target_dir, "app") == "reg=400 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=0"

        # Restore normal ZRUST_REUSE_TOOLS with a body edit, then verify damaged blob fails closed
        replace_exact(leaf_rs, "    400\n", "    500\n")
        _, _ = build_workspace(zrust, ws, target_dir, wrapper, log)
        mid_reuse = mid_rmeta.parent.parent / "zrust-reuse"
        blobs = sorted(mid_reuse.glob("*.zr"))
        assert blobs, "expected cached .zr blobs for mid"
        # Copy-on-write break hardlink and corrupt one blob
        corrupted = bytearray(blobs[0].read_bytes())
        corrupted[0] ^= 0xFF
        blobs[0].unlink()
        blobs[0].write_bytes(bytes(corrupted))
        replace_exact(leaf_rs, "    500\n", "    600\n")
        _, live = build_workspace(zrust, ws, target_dir, wrapper, log)
        assert "mid" in live, f"damaged mid blob must rebuild mid, got {live}"
        assert run_bin(target_dir, "app") == "reg=600 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=0"

        # 14. Default (unset ZRUST_REUSE) leaves reuse OFF with zero zrust-reuse files created
        default_target = tmp / "default-target"
        env_def = os.environ.copy()
        env_def.pop("ZRUST_REUSE", None)
        env_def["CARGO_TARGET_DIR"] = str(default_target)
        env_def["ZRUST_RUSTC"] = str(wrapper)
        if log.exists():
            log.unlink()
        subprocess.run([str(zrust), "cargo", "build"], cwd=ws, env=env_def, check=True, capture_output=True)
        assert not list(default_target.rglob("zrust-reuse")), "default (ZRUST_REUSE unset) must not create zrust-reuse"
        replace_exact(leaf_rs, "    600\n", "    700\n")
        if log.exists():
            log.unlink()
        subprocess.run([str(zrust), "cargo", "build"], cwd=ws, env=env_def, check=True, capture_output=True)
        live_def = read_live_crates(log)
        for name in ("leaf", "mid", "top", "app", "app_direct"):
            assert name in live_def, f"default (ZRUST_REUSE unset) must rebuild {name}, got {live_def}"
        assert run_bin(default_target, "app") == "reg=700 gen=12 inl=20 alw=40 cfn=16 cst=99 mac=222 pm=800 feat=0"

        # 15. Prepared Cargo set excludes zrust-reuse and zrust-compile.lock (zero store bloat)
        sets_dir = tmp / "sets"
        sets_dir.mkdir()
        prep_target = tmp / "prep-target"
        env = os.environ.copy()
        env["CARGO_TARGET_DIR"] = str(prep_target)
        env["ZRUST_CARGO_SETS"] = str(sets_dir)
        env["ZRUST_REUSE"] = "1"
        subprocess.run([str(zrust), "cargo", "prepare"], cwd=ws, env=env, check=True, capture_output=True)
        leaked = [
            p for p in sets_dir.rglob("*")
            if p.name in ("zrust-reuse", "zrust-compile.lock", "zrust-stage")
        ]
        assert not leaked, f"prepared set leaked reuse files: {leaked}"

    print("strict debug crate reuse ok")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
