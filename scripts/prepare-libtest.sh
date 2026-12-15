#!/bin/sh
# A new, dedicated target keeps Cargo's normal test artifacts independent.
set -eu
test "$#" -eq 1 || { echo 'usage: prepare-libtest.sh <new-target-directory>' >&2; exit 2; }
case "$1" in
    /*) ;;
    *) echo 'pass an absolute path for the new Cargo target' >&2; exit 2 ;;
esac
driver="$(cd "$(dirname "$0")/.." && pwd)/zig-out/bin/zrust-rustc"
test -x "$driver" || { echo 'run mise run build first' >&2; exit 1; }
mkdir "$1"
# An empty input plus force:test asks the pinned rustc to package its own
# test runtime. rustc still computes the dependency format of each test.
ZRUST_BACKEND=zjit-debug "$driver" -Zunstable-options -Cprefer-dynamic \
    -Cdebuginfo=2 -Csplit-debuginfo=unpacked --crate-type=dylib \
    --crate-name=zrust_test --extern force:test -o "$1/libzrust_test.dylib" - </dev/null
