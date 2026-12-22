"""Derive the next stable tag from Git's local tag snapshot."""
import re
import subprocess
import sys

PATTERN = re.compile(r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)")


def next_version(tags, bump):
    stable = [tuple(map(int, match.groups())) for tag in tags if (match := PATTERN.fullmatch(tag))]
    previous = max(stable, default=(0, 0, 0))
    index = ("major", "minor", "patch").index(bump)
    version = list(previous)
    version[index] += 1
    version[index + 1:] = [0] * (2 - index)
    return ".".join(map(str, version)), "v" + ".".join(map(str, previous)) if stable else ""


if __name__ == "__main__":
    tags = subprocess.check_output(["git", "tag", "--list"], text=True).splitlines()
    version, previous = next_version(tags, sys.argv[1])
    print(f"version={version}\nprevious={previous}")
