#!/usr/bin/env python3
"""Generate exact-version, digest-pinned installation metadata from release archives."""
import argparse
import hashlib
import re
from pathlib import Path

TARGETS = (
    ("aarch64-apple-darwin", "macos-arm64", ("on_macos", "on_arm")),
    ("x86_64-unknown-linux-gnu", "linux-x64", ("on_linux", "on_intel")),
)
REPO = "https://github.com/pyrlyn/zrust"

def generate(version, artifacts, output):
    # Encode the license of the checked-out release, not a pending license PR.
    marker = Path("LICENSE.spdx")
    spdx = marker.read_text(encoding="utf-8").strip() if marker.is_file() else "Apache-2.0"
    if spdx not in ("Apache-2.0", "GPL-3.0-or-later"):
        raise ValueError("unexpected project license identifier")
    if not re.fullmatch(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)", version):
        raise ValueError("expected an unprefixed stable major.minor.patch version")
    names = {f"zrust-v{version}-{target}.tar.gz" for target, _, _ in TARGETS}
    sums = {}
    for line in (artifacts / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
        fields = re.fullmatch(r"([0-9a-f]{64}) [ *]([A-Za-z0-9._-]+)", line)
        if not fields:
            raise ValueError("invalid SHA256SUMS entry")
        digest, name = fields.groups()
        if name in sums:
            raise ValueError(f"duplicate checksum for {name}")
        sums[name] = digest
    if set(sums) != names:
        raise ValueError("SHA256SUMS must name exactly the two release archives")
    for name, expected in sums.items():
        with (artifacts / name).open("rb") as asset:
            if hashlib.file_digest(asset, "sha256").hexdigest() != expected:
                raise ValueError(f"checksum mismatch for {name}")

    ruby = [
        "class Zrust < Formula",
        '  desc "Experimental Rust compiler backend written in Zig"',
        f'  homepage "{REPO}"',
        f'  version "{version}"',
        f'  license "{spdx}"',
    ]
    mise = [
        '[tools."github:pyrlyn/zrust"]',
        f'version = "{version}"',
        'strip_components = 1',
        'bin_path = "bin"',
        "",
        '[tools."github:pyrlyn/zrust".platforms]',
    ]
    # Homebrew's platform blocks, not a class-level `if ... odie`: a formula is loaded on every platform that reads
    # the tap, and only the matching block gets a URL.
    for target, platform, (os_block, cpu_block) in TARGETS:
        name = f"zrust-v{version}-{target}.tar.gz"
        digest = sums[name]
        ruby.extend([
            f"  {os_block} do",
            f"    {cpu_block} do",
            f'      url "{REPO}/releases/download/v{version}/{name}"',
            f'      sha256 "{digest}"',
            "    end",
            "  end",
        ])
        mise.append(f'{platform} = {{ asset_pattern = "{name}", checksum = "sha256:{digest}" }}')
    ruby.extend([
        "",
        "  def install",
        # The archive's lib/ holds private copies of libLLVM, libc++, zlib and zstd. Linked into Homebrew's shared
        # lib/ they would clash with those formulae; the driver finds lib/ next to the bin/ it runs from.
        '    libexec.install "bin", "lib"',
        '    bin.install_symlink Dir[libexec/"bin/*"]',
        '    pkgshare.install "LICENSE", "THIRD_PARTY_LICENSES"',
        '    pkgshare.install Dir["NOTICE", "LICENSE-APACHE", "LICENSE.spdx"]',
        "  end",
        "",
        "  def caveats",
        '    <<~EOS',
        '      ZRust still needs Rustup and its matching Rust compiler:',
        '        rustup toolchain install nightly-2026-11-24 --component rust-src --component rustc-dev --component llvm-tools',
        '    EOS',
        '  end',
        '',
        "  test do",
        '    system bin/"zrust", "--help"',
        "  end",
        "end",
    ])
    output.mkdir(parents=True, exist_ok=True)
    (output / "zrust.rb").write_text("\n".join(ruby) + "\n", encoding="utf-8")
    (output / "zrust.mise.toml").write_text("\n".join(mise) + "\n", encoding="utf-8")

if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("version")
    parser.add_argument("artifacts", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    generate(args.version, args.artifacts, args.output)
