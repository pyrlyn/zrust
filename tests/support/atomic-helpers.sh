#!/bin/sh
# Exercise the standalone code generator with the same atomic operations as the run-pass test.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" -Ccodegen-units=1 --out-dir "$work"
# The allocator unit does not need helpers.
unit=$(grep -l atomic_xadd "$work"/*.zrmir)

# rustc may have hard-linked the previous output into its incremental directory.
echo original > "$work/retained.o"
ln "$work/retained.o" "$work/helpers.o"
"$codegen" --in "$unit" --out "$work/unit.o" --helpers "$work/helpers.o"
test -s "$work/helpers.o"
echo original | cmp - "$work/retained.o"
