#!/bin/sh
# Explicit strict cache must work without any LLVM library installed beside the executable.
set -eu
codegen=$1
modules=$2
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1 ZRUST_OBJECT_CACHE="$work/cache"
unset ZRUST_ZJIT_VERBOSE
for module in "$modules"/*.zrmir; do
    name=$(basename "$module")
    "$codegen" --in "$module" --out "$work/$name.cold.o" 2>"$work/cold.log"
    "$codegen" --in "$module" --out "$work/$name.warm.o" 2>"$work/warm.log"
    grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/cold.log"
    grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/warm.log"
    cmp "$work/$name.cold.o" "$work/$name.warm.o"

    ZRUST_BACKEND=auto "$codegen" --in "$module" --out "$work/auto.o" 2>"$work/auto.log"
    ZRUST_BACKEND=auto "$codegen" --in "$module" --out "$work/hit.o" 2>"$work/hit.log"
    cmp "$work/cold.log" "$work/auto.log"
    cmp "$work/warm.log" "$work/hit.log"
    cmp "$work/auto.o" "$work/hit.o"

    # On a target whose helper symbol reader needs LLVM, a missing library cannot turn a warm
    # strict build into a failure: bypass that cache hit and compile again. The strict fixture
    # can compile without helper calls, and enabling the capability uses a separate key.
    "$codegen" --in "$module" --out "$work/$name.cap-cold.o" --helpers "$work/$name.cap-cold.helpers.o" 2>"$work/cap-cold.log"
    "$codegen" --in "$module" --out "$work/$name.cap-warm.o" --helpers "$work/$name.cap-warm.helpers.o" 2>"$work/cap-warm.log"
    grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/cap-cold.log"
    if ! grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/cap-warm.log"; then
        grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=1 llvm_compile=0 llvm_helpers=0 llvm_inspect=1 llvm_version=0' "$work/cap-warm.log"
    fi
    cmp "$work/$name.cap-cold.o" "$work/$name.cap-warm.o"
    test ! -e "$work/$name.cap-cold.helpers.o"
    test ! -e "$work/$name.cap-warm.helpers.o"
done
printf '%s\n' 'lone strict native cache ok'
