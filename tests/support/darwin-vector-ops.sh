#!/bin/sh
set -eu
driver=$1
source=$2
unsupported=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
rustup run nightly-2026-11-24 rustc "$source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -o "$work/stock"
"$work/stock" >"$work/stock.stdout"
for mode in zjit auto llvm; do
    ZRUST_BACKEND="$mode" "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -o "$work/$mode" 2>"$work/$mode.log"
    if [ "$mode" != llvm ]; then
        grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/$mode.log"
    fi
    "$work/$mode" >"$work/$mode.stdout"
    cmp "$work/stock.stdout" "$work/$mode.stdout"
done
for kind in eq ne reduce_shape reduce_any shape; do
    if [ "$kind" = shape ]; then input=$unsupported; set --; else input=$source; set -- --cfg "with_$kind"; fi
    rustup run nightly-2026-11-24 rustc "$input" --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$@" -o "$work/$kind-stock"
    "$work/$kind-stock" >"$work/$kind-stock.stdout"
    if ZRUST_BACKEND=zjit "$driver" rustc "$input" --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$@" -o "$work/$kind-native" 2>"$work/$kind.log"; then
        echo "strict accepted unsupported $kind" >&2; exit 1
    fi
    if [ "$kind" = eq ]; then
        grep -Fq 'the intrinsic `simd_eq` is not supported by zjit' "$work/$kind.log"
    elif [ "$kind" = ne ]; then
        grep -Fq 'the intrinsic `simd_ne` is not supported by zjit' "$work/$kind.log"
    elif [ "$kind" = reduce_shape ]; then
        grep -Fq 'the intrinsic `simd_reduce_all` is not supported by zjit' "$work/$kind.log"
    elif [ "$kind" = reduce_any ]; then
        grep -Fq 'the intrinsic `simd_reduce_any` is not supported by zjit' "$work/$kind.log"
    else
        grep -Fq 'the intrinsic `simd_splat` is not supported by zjit' "$work/$kind.log"
    fi
    ZRUST_BACKEND=auto "$driver" rustc "$input" --edition=2024 -Ccodegen-units=1 -Copt-level=0 "$@" -o "$work/$kind-auto" 2>"$work/$kind-auto.log"
    grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/$kind-auto.log"
    "$work/$kind-auto" >"$work/$kind-auto.stdout"
    cmp "$work/$kind-stock.stdout" "$work/$kind-auto.stdout"
done
printf '%s\n' 'darwin vector ops ok'
