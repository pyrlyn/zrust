#!/bin/sh
# Exercise the standalone code generator with the same atomic operations as the run-pass test.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit
export ZRUST_OBJECT_CACHE="$work/cache"
unset ZRUST_ZJIT_VERBOSE
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" -Ccodegen-units=1 --out-dir "$work"
# The allocator unit does not need helpers.
unit=$(grep -l atomic_xadd "$work"/*.zrmir)

# rustc may have hard-linked the previous output into its incremental directory.
echo original > "$work/retained.o"
ln "$work/retained.o" "$work/helpers.o"
ZRUST_BACKEND_AUDIT=1 "$codegen" --in "$unit" --out "$work/unit.o" --helpers "$work/helpers.o" 2>"$work/audit"
# Strict native unit lowering uses native cache identity. Only Apple arm64 has a native writer of the helpers.
case $(uname -sm) in
    "Darwin arm64") llvm=0;;
    *) llvm=1;;
esac
grep -Fxq "zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=$llvm llvm_compile=0 llvm_helpers=$llvm llvm_inspect=0 llvm_version=0" "$work/audit"
test -s "$work/helpers.o"
echo original | cmp - "$work/retained.o"

# A warm cache must not bypass the strict backend's refusal without --helpers.
if "$codegen" --in "$unit" --out "$work/standalone.o" 2>"$work/refusal"; then
    echo "zjit reused an object requiring missing atomic helpers" >&2
    exit 1
fi
grep -q 'atomic_.*is not supported by zjit' "$work/refusal"

# Checking modules must not copy or regenerate helpers from a previous compilation.
"$codegen" --check --in "$unit" --helpers-from "$work/helpers.o" --helpers "$work/checked.o" > /dev/null
test ! -e "$work/checked.o"

# Unit-only native selection above permits LLVM helpers. Strict debug covers the entire build.
if test $llvm = 0; then
    ZRUST_OBJECT_CACHE= ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1 "$driver" rustc "$source" -Ccodegen-units=1 -o "$work/strict" 2>"$work/strict.log"
    grep -q 'success=1 .*llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/strict.log"
    "$work/strict" | grep -Fxq 'threads 80000'
    exit 0
fi
if ZRUST_OBJECT_CACHE= ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1 "$driver" rustc "$source" -Ccodegen-units=1 -o "$work/strict" 2>"$work/strict.log"; then
    cat "$work/strict.log" >&2
    echo 'strict debug silently used LLVM atomic helpers' >&2
    exit 1
fi
grep -q 'atomic helper set is not supported by zjit' "$work/strict.log"
grep -q 'success=0 .*llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/strict.log"
test ! -e "$work/strict"
