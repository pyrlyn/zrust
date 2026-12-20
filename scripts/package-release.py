"""Package a native distribution and relocate the LLVM runtime from its build prefix."""
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile


def command(*args):
    return subprocess.check_output(args, text=True).strip()


VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")
TRIPLES = {"aarch64-apple-darwin": ("Darwin", "arm64"), "x86_64-unknown-linux-gnu": ("Linux", "x86_64")}


def package(version, triple, built, out):
    # Both go into the archive's path: only a stable version and a known triple may.
    if not VERSION.fullmatch(version):
        raise ValueError("invalid stable version")
    triple = next((known for known in TRIPLES if known == triple), None)
    if triple is None or TRIPLES[triple] != (platform.system(), platform.machine()):
        raise ValueError("package on the matching native runner")
    mac = triple == "aarch64-apple-darwin"
    prefix = Path(command("llvm-config", "--prefix")).resolve()
    llvm_dir = Path(command("llvm-config", "--libdir")).resolve()
    name = f"zrust-v{version}-{triple}"
    with tempfile.TemporaryDirectory() as temp:
        root = Path(temp) / name
        shutil.copytree(built / "bin", root / "bin")
        shutil.copytree(built / "lib", root / "lib")
        lib = root / "lib"
        backend = next(lib.glob("libzrust_codegen_llvm.*"))
        seen = {}
        def relocate(source, dest):
            old = seen.setdefault(dest.name, source.resolve())
            if old != source.resolve():
                raise ValueError(f"conflicting runtime dependency: {dest.name}")
            if dest != backend and dest.exists():
                return
            if dest != backend:
                shutil.copy2(source, dest)
            if mac:
                deps = command("otool", "-L", source).splitlines()[1:]
                for line in deps:
                    dep = line.strip().split(" (", 1)[0]
                    if Path(dep).name == source.name:
                        continue  # Mach-O dylib install ID, not a dependency.
                    candidate = llvm_dir / Path(dep).name if dep.startswith("@") else Path(dep)
                    if dep.startswith(("/usr/lib/", "/System/Library/")):
                        continue
                    if not candidate.is_file() or not candidate.resolve().is_relative_to(prefix):
                        raise ValueError(f"unresolved runtime dependency: {dep}")
                    replacement = lib / Path(dep).name
                    if replacement != dest:
                        relocate(candidate, replacement)
                    subprocess.run(["install_name_tool", "-change", dep, f"@loader_path/{replacement.name}", dest], check=True)
                subprocess.run(["codesign", "--force", "--sign", "-", dest], check=True)
            else:
                deps = command("ldd", source).splitlines()
                for line in deps:
                    if "not found" in line:
                        raise ValueError(line.strip())
                    match = re.search(r"^\s*(\S+) => (\/\S+)", line)
                    if not match:
                        continue
                    soname, location = match.groups()
                    candidate = Path(location).resolve()
                    if candidate.is_relative_to(prefix):
                        relocate(candidate, lib / soname)
                    elif not candidate.is_relative_to("/usr/lib") and not candidate.is_relative_to("/lib") and not candidate.is_relative_to("/lib64"):
                        raise ValueError(f"unexpected runtime dependency: {candidate}")
                subprocess.run(["patchelf", "--set-rpath", "$ORIGIN", dest], check=True)

        relocate(built / "lib" / backend.name, backend)
        shutil.copyfile("LICENSE", root / "LICENSE")
        for optional_notice in ("NOTICE", "LICENSE-APACHE", "LICENSE.spdx"):
            if Path(optional_notice).is_file():
                shutil.copyfile(optional_notice, root / optional_notice)
        notices = root / "THIRD_PARTY_LICENSES"
        installed = prefix / "share" / "licenses"
        if installed.is_dir():
            shutil.copytree(installed, notices, dirs_exist_ok=True)
        # Conda recipes may leave notices in their unpacked package metadata.
        for meta in sorted((prefix / "conda-meta").glob("*.json")):
            record = json.loads(meta.read_text())
            extracted = record.get("extracted_package_dir") or (record.get("link") or {}).get("source")
            package_name = record.get("name", "")
            if not extracted or not re.fullmatch(r"[A-Za-z0-9._-]+", package_name):
                continue
            source = Path(extracted) / "info" / "licenses"
            if source.is_dir():
                shutil.copytree(source, notices / package_name, dirs_exist_ok=True)
        if not any(p.is_file() and p.stat().st_size > 0 for p in notices.rglob("*")):
            raise ValueError("bundled LLVM dependencies have no collected third-party notices")
        out.mkdir(parents=True, exist_ok=True)
        archive = out / (name + ".tar.gz")
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(root, arcname=name)
        with archive.open("rb") as stream:
            digest = hashlib.sha256()
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
            checksum = digest.hexdigest()
        archive.with_suffix(".gz.sha256").write_text(f"{checksum}  {archive.name}\n")
        return archive


def workspace_dir(name):
    """A directory inside the checkout, named relative to it: the build output read from, or the archive folder."""
    root = Path.cwd().resolve()
    path = (root / name).resolve()
    if not name or Path(name).anchor or not path.is_relative_to(root) or path == root:
        raise ValueError(f"expected a directory inside the checkout: {name!r}")
    return path


def main(argv):
    if len(argv) != 5:
        raise SystemExit("usage: package-release.py VERSION TRIPLE BUILT OUT")
    if not VERSION.fullmatch(argv[1]):
        raise SystemExit("invalid stable version")
    try:
        built, out = workspace_dir(argv[3]), workspace_dir(argv[4])
    except ValueError as error:
        raise SystemExit(str(error))
    package(argv[1], argv[2], built, out)


if __name__ == "__main__":
    main(sys.argv)
