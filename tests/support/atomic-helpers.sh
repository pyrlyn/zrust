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
# Strict native unit lowering still needs LLVM for the cache identity and for the helper object itself.
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=1 llvm_compile=0 llvm_helpers=1 llvm_inspect=0 llvm_version=1' "$work/audit"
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
