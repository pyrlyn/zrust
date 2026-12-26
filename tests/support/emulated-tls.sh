#!/bin/sh
# emulated-tls.sh <zrust-codegen> <directory of ZRMIR modules>
#
# Prints the control variable LLVM gets for the emulated thread-local static of `emulated_tls.rs`: its size, its
# alignment, the index the runtime fills in and the template. The runtime copies as many bytes of the template as the
# size says for each thread, so a size that is too large reads past its end.
set -eu
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
at=0
for module in "$2"/*.zrmir; do
    [ -f "$module" ] || { echo "no module in $2" >&2; exit 1; }
    at=$((at + 1))
    ZRUST_BACKEND=llvm "$1" --in "$module" --out "$out/$at.ll" --emit=llvm-ir
done
cat "$out"/*.ll | grep '__emutls_v\.zrust_test_tls.* = .*{ i64 [0-9]*, i64 [0-9]*, ptr null, ptr '
