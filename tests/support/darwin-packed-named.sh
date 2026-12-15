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
# A cast to an array of registers stays outside the packed named ABI.
rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_wide_cast -Clink-arg="$work/probe.o" -o "$work/cast-stock"
"$work/cast-stock" >"$work/cast-stock.stdout"
if ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_wide_cast -Clink-arg="$work/probe.o" -o "$work/cast-native" 2>"$work/cast-native.log"; then
    echo 'strict accepted an unproven mixed cast/narrow stack ABI' >&2; exit 1
fi
grep -q 'mixing packed named stack arguments with an unproven cast layout' "$work/cast-native.log"
ZRUST_BACKEND=auto "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_wide_cast -Clink-arg="$work/probe.o" -o "$work/cast-auto" 2>"$work/cast-auto.log"
grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/cast-auto.log"
"$work/cast-auto" >"$work/cast-auto.stdout"
cmp "$work/cast-stock.stdout" "$work/cast-auto.stdout"
printf '%s\n' 'darwin packed named ABI ok'
