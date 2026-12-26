#!/usr/bin/env python3
"""Starts of a JIT program: the runner before the stored image, this one without it, from it, and after an edit of
one input; and the start that stores it.

Usage: bench_jit_image.py <old zrust-jit> <new zrust-jit> <manifest> <scratch directory> <rounds> [input name...]
[-- program arguments]. Prints a row per start; the manifest and its inputs are only read.

An edit is one letter of a constant string changed in a copy of the input, to and fro, so every such start patches.
Each round takes the kinds in the opposite order of the one before."""

import os
import re
import struct
import subprocess
import sys
import time

own, _, program = " ".join(sys.argv[1:]).partition(" -- ")
old, new, manifest, scratch, rounds, *edited = own.split()
os.makedirs(scratch, exist_ok=True)
text = open(manifest).read()


def constants(b, base):
    """Where the `__const` sections of the object at `base` are."""
    at = base + 32
    for _ in range(struct.unpack_from("<I", b, base + 16)[0]):
        command, size = struct.unpack_from("<II", b, at)
        if command == 0x19:
            for k in range(struct.unpack_from("<I", b, at + 64)[0]):
                section = at + 72 + 80 * k
                length = struct.unpack_from("<Q", b, section + 40)[0]
                offset, _, _, relocations = struct.unpack_from("<IIII", b, section + 48)
                if b[section : section + 16].rstrip(b"\0") == b"__const" and length and not relocations:
                    yield base + offset, length
        at += size


def versions(path):
    b = open(path, "rb").read()
    for m in re.finditer(rb"\xcf\xfa\xed\xfe\x0c\0\0\x01", b):
        for offset, length in constants(b, m.start()):
            letters = re.search(rb"[a-z ]{24}", b[offset : offset + length])
            if letters:
                at = offset + letters.start() + 3
                return b, b[:at] + bytes([b[at] ^ 1]) + b[at + 1 :]
    sys.exit(f"no string to edit in {path}")


def start(runner, image):
    t = time.perf_counter()
    r = subprocess.run([runner, f"{scratch}/manifest", *program.split()], env=os.environ | {"ZRUST_JIT_IMAGE": image}, capture_output=True, text=True)
    ms = (time.perf_counter() - t) * 1000
    if r.returncode:
        sys.exit(f"{runner} fails: {r.stderr}")
    return ms, " ".join(re.findall(r"image: (\w+)", r.stderr)) or "-"


def fresh(manifest_text):
    with open(f"{scratch}/manifest", "w") as f:
        f.write(manifest_text)
    for name in ["image", "patch"]:
        if os.path.exists(f"{scratch}/{name}"):
            os.unlink(f"{scratch}/{name}")
    start(new, "always")


print("round\tedited\tkind\tms\timage")
fresh(text)
kinds = {"before": (old, ""), "off": (new, "off"), "image": (new, "explain")}
for n in range(int(rounds)):
    for kind in list(kinds)[:: 1 if n % 2 else -1]:
        print(n, "-", kind, "%.2f\t%s" % start(*kinds[kind]), sep="\t")
for n in range(int(rounds)):
    os.unlink(f"{scratch}/image")
    print(n, "-", "store", "%.2f\t%s" % start(new, "always,explain"), sep="\t")
for name in edited:
    path = next(line.split(" ", 1)[1] for line in text.splitlines() if name in line)
    both = versions(path)
    copy = f"{scratch}/{os.path.basename(path)}"
    with open(copy, "wb") as f:
        f.write(both[0])
    fresh(text.replace(path, copy))
    for n in range(int(rounds)):
        os.unlink(copy)
        with open(copy, "wb") as f:
            f.write(both[(n + 1) % 2])
        for kind in ["before", "patch"][:: 1 if n % 2 else -1] + ["again"]:
            print(n, name, kind, "%.2f\t%s" % start(old if kind == "before" else new, "explain"), sep="\t")
    os.unlink(copy)
