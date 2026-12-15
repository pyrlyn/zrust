"""Offline storage experiment for completed ZRust sessions in a private Cargo profile.

Run restore before the next Cargo invocation. Leave objects, work products,
binaries and debug maps in their original locations even while packed.
"""

import argparse
from contextlib import ExitStack
import fcntl
import hashlib
import os
from pathlib import Path
import re
import stat
import sys
import tempfile
import zlib


MAGIC = b"zrust-t24\x01"
CHUNK = 256 * 1024
FILES = ("dep-graph.bin", "query-cache.bin")


def regular(path):
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise ValueError(f"expected a private regular file: {path}")
    return info


def lock(stack, path):
    regular(path)
    handle = stack.enter_context(path.open("r+b"))
    # Cover Cargo and rustc lock implementations. Never wait behind a build.
    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    if sys.platform == "linux":  # Darwin unifies both lock namespaces.
        fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)


def encode(source, dest, key):
    digest = hashlib.sha256(key)
    codec = zlib.compressobj(1)
    dest.write(MAGIC + bytes(digest.digest_size))
    while chunk := source.read(CHUNK):
        digest.update(chunk)
        dest.write(codec.compress(chunk))
    dest.write(codec.flush())
    dest.seek(len(MAGIC))
    dest.write(digest.digest())


def decode(source, key, dest=None, compare=None):
    digest = hashlib.sha256(key)
    if source.read(len(MAGIC)) != MAGIC:
        raise ValueError("unknown ZRust storage format")
    expected = source.read(digest.digest_size)
    codec = zlib.decompressobj()
    while chunk := codec.unconsumed_tail or source.read(CHUNK):
        try:
            data = codec.decompress(chunk, CHUNK)
        except zlib.error as error:
            raise ValueError("corrupt ZRust session") from error
        if codec.unused_data:
            raise ValueError("trailing data in ZRust session")
        digest.update(data)
        if compare and compare.read(len(data)) != data:
            raise ValueError("conflicting cache files")
        if dest:
            dest.write(data)
    if not codec.eof or expected != digest.digest() or (compare and compare.read(1)):
        raise ValueError("incomplete, conflicting or mismatched ZRust session")


def convert(raw, key, action, guard):
    packed = raw.with_name(raw.name + ".zrust")
    src, dst = (raw, packed) if action == "pack" else (packed, raw)
    if not os.path.lexists(src):
        return
    info = regular(src)
    if os.path.lexists(dst):
        # Interrupted after publication. Only finish if both copies agree.
        regular(dst)
        guard.mkdir(exist_ok=True)
        with packed.open("rb") as archive, raw.open("rb") as original:
            decode(archive, key, compare=original)
    else:
        with tempfile.NamedTemporaryFile(dir=src.parent, prefix=".t24-") as stage, src.open("rb") as source:
            if action == "pack":
                encode(source, stage, key)
                stage.seek(0)
                source.seek(0)
                decode(stage, key, compare=source)
                if os.fstat(stage.fileno()).st_size >= info.st_size:
                    return
            else:
                decode(source, key, dest=stage)
            stage.flush()
            os.fchmod(stage.fileno(), stat.S_IMODE(info.st_mode))
            os.utime(stage.name, ns=(info.st_atime_ns, info.st_mtime_ns))
            os.fsync(stage.fileno())
            # Publish without clobbering an existing path. The temporary
            # name goes away before we remove the verified source.
            guard.mkdir(exist_ok=True)
            os.link(stage.name, dst)
    current = regular(src)
    if (current.st_ino, current.st_size, current.st_mtime_ns) != (info.st_ino, info.st_size, info.st_mtime_ns):
        raise ValueError(f"file changed during conversion: {src}")
    src.unlink()


def transform(profile, action):
    if action not in ("pack", "restore"):
        raise ValueError(action)
    root = profile / "incremental"
    if not stat.S_ISDIR(root.lstat().st_mode):
        raise ValueError(f"expected a real directory: {root}")
    with ExitStack() as locks:
        for name in (".cargo-lock", ".cargo-build-lock", ".cargo-artifact-lock"):
            lock(locks, profile / name)
        guard = root / ".zrust-packed"
        if os.path.lexists(guard) and not stat.S_ISDIR(guard.lstat().st_mode):
            raise ValueError(f"invalid storage guard: {guard}")
        for crate in sorted(root.iterdir()):
            if not stat.S_ISDIR(crate.lstat().st_mode):
                continue
            for session in sorted(crate.iterdir()):
                match = re.fullmatch(r"(s-[a-z0-9]+-[a-z0-9]+)-[a-z0-9]+", session.name)
                if not match or not stat.S_ISDIR(session.lstat().st_mode):
                    continue
                marker = session / "zrust-backend-identity"
                if not os.path.lexists(marker):
                    continue
                with ExitStack() as held:
                    lock(held, crate / (match[1] + ".lock"))
                    if regular(marker).st_size != 16 or not re.fullmatch(b"[0-9a-f]{16}", identity := marker.read_bytes()):
                        raise ValueError(f"invalid ZRust identity in {session}")
                    for name in FILES:
                        path = session / name
                        convert(path, identity + os.fsencode(path.relative_to(root)), action, guard)
        if action == "restore" and guard.exists():
            if any(root.glob("*/*/*.bin.zrust")):
                raise ValueError("unrecognized packed sessions remain")
            guard.rmdir()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("pack", "restore"))
    parser.add_argument("profile", type=Path, help="private target/debug directory")
    args = parser.parse_args()
    try:
        transform(args.profile, args.action)
    except (OSError, ValueError) as error:
        parser.exit(1, f"{error}\nFix the error and run restore before using Cargo.\n")
