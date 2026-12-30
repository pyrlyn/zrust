#!/bin/sh
# Check native helper-name recovery from rustc incremental reuse and object-cache hits.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit ZRUST_CODEGEN_THREADS=1 ZRUST_BACKEND_AUDIT=1 ZRUST_INCREMENTAL=always
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
cp "$source" "$work/fixture.rs"
for phase in cold warm edit revert; do
    case "$phase" in
        edit) sed 's/atomic bitwise leaf ok/atomic bitwise leaf edited/' "$source" >"$work/fixture.rs";;
        revert) cp "$source" "$work/fixture.rs";;
    esac
    "$driver" rustc "$work/fixture.rs" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Cdebuginfo=2 -Cincremental="$work/inc" -o "$work/fixture" 2>"$work/$phase.log"
    "$work/fixture" >"$work/$phase.stdout"
    case "$phase" in
        warm) grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$phase.log";;
        *) grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$phase.log";;
    esac
done
grep -Fxq 'atomic bitwise leaf ok' "$work/cold.stdout"
cmp "$work/cold.stdout" "$work/warm.stdout"
cmp "$work/cold.stdout" "$work/revert.stdout"
grep -Fxq 'atomic bitwise leaf edited' "$work/edit.stdout"

ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 --out-dir "$work"
unit=$(grep -l atomic_nand "$work"/*.zrmir)
export ZRUST_OBJECT_CACHE="$work/cache"
for phase in cold warm; do
    "$codegen" --in "$unit" --out "$work/$phase.o" --helpers "$work/$phase.helpers.o" 2>"$work/cache-$phase.log"
done
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/cache-cold.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/cache-warm.log"
cmp "$work/cold.o" "$work/warm.o"
cmp "$work/cold.helpers.o" "$work/warm.helpers.o"
# The same executable bytes in a directory with no lib beside it have the same strict native key.
mkdir -p "$work/lone/bin"
cp "$codegen" "$work/lone/bin/zrust-codegen"
"$work/lone/bin/zrust-codegen" --in "$unit" --out "$work/lone.o" --helpers "$work/lone.helpers.o" 2>"$work/lone.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/lone.log"
cmp "$work/warm.o" "$work/lone.o"
cmp "$work/warm.helpers.o" "$work/lone.helpers.o"

# A malformed recognized symbol table must fail, not quietly lose the helper set.
unset ZRUST_OBJECT_CACHE
for magic in '\317\372\355\376' '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\001\000'; do
    printf "$magic" >"$work/bad.o"
    if "$codegen" --in "$unit" --out "$work/bad-unit.o" --helpers "$work/bad-helpers.o" --helpers-from "$work/bad.o" 2>"$work/bad.log"; then
        echo "accepted a truncated helper object" >&2
        exit 1
    fi
    grep -q 'cannot read the helpers' "$work/bad.log"
    test ! -e "$work/bad-helpers.o"
done
printf '%s\n' 'native atomic symbols ok'
