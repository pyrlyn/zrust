#!/bin/sh
# Compare the narrow native path with a C ABI oracle and retain refusal of true
# variadic and indirect calls. The C callee is compiled independently by clang.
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
"$clang" -target arm64-apple-macosx11.0.0 -O2 -c "$c_source" -o "$work/probe.o"

rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/stock"
"$work/stock" >"$work/stock.stdout"
ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/native" 2>"$work/native.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/native.log"
"$work/native" >"$work/native.stdout"
cmp "$work/stock.stdout" "$work/native.stdout"

for mode in with_indirect with_indirect_fixed with_fp with_named_fp with_named_spill with_aggregate with_narrow with_cap; do
    rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "$mode" -Clink-arg="$work/probe.o" -o "$work/$mode-stock"
    "$work/$mode-stock" >"$work/$mode-stock.stdout"
    cmp "$work/stock.stdout" "$work/$mode-stock.stdout"
    if ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "$mode" -Clink-arg="$work/probe.o" -o "$work/$mode" 2>"$work/$mode.log"; then
        echo "strict accepted unsupported $mode C variadic ABI" >&2
        exit 1
    fi
    grep -q 'a C-variadic function is not supported by zjit' "$work/$mode.log"
    ZRUST_BACKEND=auto "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "$mode" -Clink-arg="$work/probe.o" -o "$work/$mode" 2>"$work/$mode-auto.log"
    "$work/$mode" >"$work/$mode.stdout"
    cmp "$work/$mode-stock.stdout" "$work/$mode.stdout"
done
printf '%s\n' 'darwin fixed variadic ABI ok'
