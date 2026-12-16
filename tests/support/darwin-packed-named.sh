#!/bin/sh
# Independent Clang C ABI oracle, Rust caller and callee in both directions.
set -eu
driver=$1
c_source=$2
rust_source=$3
llvm_bin=$4
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
clang="$llvm_bin/clang"
if [ ! -x "$clang" ]; then clang=$(xcrun --find clang); fi
"$clang" -target arm64-apple-macosx11.0.0 -O2 -Wall -Werror -c "$c_source" -o "$work/probe.o"
for mode in stock native; do
    if [ "$mode" = stock ]; then
        rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/$mode"
    else
        ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/$mode" 2>"$work/native.log"
        grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/native.log"
    fi
    "$work/$mode" >"$work/$mode.stdout"
done
cmp "$work/stock.stdout" "$work/native.stdout"
# zjit returns at most two registers; a C struct of three floats comes back in three.
rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-stock"
"$work/three-stock" >"$work/three-stock.stdout"
if ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-native" 2>"$work/three-native.log"; then
    echo 'strict accepted a result in three registers' >&2; exit 1
fi
grep -q 'a value returned in 3 registers' "$work/three-native.log"
ZRUST_BACKEND=auto "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-auto" 2>"$work/three-auto.log"
grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/three-auto.log"
"$work/three-auto" >"$work/three-auto.stdout"
cmp "$work/three-stock.stdout" "$work/three-auto.stdout"
printf '%s\n' 'darwin packed named ABI ok'
