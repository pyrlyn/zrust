#!/bin/sh
# Interoperate with independently compiled pinned stock Rust objects in both directions.
set -eu
driver=$1
callee=$2
caller=$3
# Sources refused where they are not supported; a pair of files that has none leaves them out.
spill=${4-}
other=${5-}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
stock() { rustup run nightly-2026-11-24 rustc --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$@"; }
native() { ZRUST_BACKEND=zjit "$driver" rustc --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$@"; }
stock --crate-type=lib --emit=obj "$callee" -o "$work/stock.o"
stock "$caller" -Clink-arg="$work/stock.o" -o "$work/stock"
"$work/stock" >"$work/stock.stdout"
native --crate-type=lib --emit=obj "$callee" -o "$work/native.o" 2>"$work/callee-native.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/callee-native.log"
# The shim may retain the CGU-qualified object filename rather than the requested basename.
set -- "$work"/native*.o
if [ "$#" -ne 1 ] || [ ! -f "$1" ]; then
    printf '%s\n' 'expected one native object from the callee build' >&2
    exit 1
fi
stock "$caller" -Clink-arg="$1" -o "$work/stock-caller"
"$work/stock-caller" >"$work/stock-caller.stdout"
cmp "$work/stock.stdout" "$work/stock-caller.stdout"
native "$caller" -Clink-arg="$work/stock.o" -o "$work/native-caller" 2>"$work/caller-native.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/caller-native.log"
"$work/native-caller" >"$work/native-caller.stdout"
cmp "$work/stock.stdout" "$work/native-caller.stdout"
for source in ${spill:+"$spill"} ${other:+"$other"}; do
    name=$(basename "$source" .rs)
    stock "$source" -o "$work/$name-stock"
    "$work/$name-stock" >"$work/$name-stock.stdout"
    # Apple's AArch64 passes both, and the interop above checks them against stock rustc; elsewhere they are refused.
    if test "$(uname -sm)" = 'Darwin arm64'; then
        native "$source" -o "$work/$name-strict" 2>"$work/$name-strict.log"
        grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$name-strict.log"
        "$work/$name-strict" >"$work/$name-strict.stdout"
        cmp "$work/$name-stock.stdout" "$work/$name-strict.stdout"
        continue
    fi
    if native "$source" -o "$work/$name-strict" 2>"$work/$name-strict.log"; then
        echo "strict accepted unsupported $name" >&2
        exit 1
    fi
    case "$source" in
        *spill*) grep -q 'passing a wide scalar pair on the stack' "$work/$name-strict.log" ;;
        *) grep -q 'passing a pair of a 128-bit integer and a float' "$work/$name-strict.log" ;;
    esac
    grep -Fq 'zrust-backend-audit-v1: success=0 units=2 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$name-strict.log"
    ZRUST_BACKEND=auto "$driver" rustc --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$source" -o "$work/$name-mixed" 2>"$work/$name-mixed.log"
    grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=1 cache=0 llvm_load=1 llvm_compile=1 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$name-mixed.log"
    "$work/$name-mixed" >"$work/$name-mixed.stdout"
    cmp "$work/$name-stock.stdout" "$work/$name-mixed.stdout"
done
printf '%s\n' 'wide Rust pair interop ok'
