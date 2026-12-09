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
native='zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0'
# Shapes and operations with no register form: zjit builds them lane by lane, so strict accepts them too.
for kind in eq ne reduce_shape reduce_any; do
    rustup run nightly-2026-11-24 rustc "$source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "with_$kind" -o "$work/$kind-stock"
    "$work/$kind-stock" >"$work/$kind-stock.stdout"
    for mode in zjit auto; do
        ZRUST_BACKEND="$mode" "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "with_$kind" -o "$work/$kind-$mode" 2>"$work/$kind-$mode.log"
        grep -Fxq "$native" "$work/$kind-$mode.log"
        "$work/$kind-$mode" >"$work/$kind-$mode.stdout"
        cmp "$work/$kind-stock.stdout" "$work/$kind-$mode.stdout"
    done
done
# What stays refused: strict fails with the reason, and by default LLVM takes the unit.
rustup run nightly-2026-11-24 rustc "$unsupported" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -o "$work/refused-stock"
"$work/refused-stock" >"$work/refused-stock.stdout"
if ZRUST_BACKEND=zjit "$driver" rustc "$unsupported" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -o "$work/refused-native" 2>"$work/refused.log"; then
    echo "strict accepted a comparison of float lanes" >&2; exit 1
fi
grep -Fq 'the intrinsic `simd_lt` of float lanes is not supported by zjit' "$work/refused.log"
ZRUST_BACKEND=auto "$driver" rustc "$unsupported" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -o "$work/refused-auto" 2>"$work/refused-auto.log"
grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/refused-auto.log"
"$work/refused-auto" >"$work/refused-auto.stdout"
cmp "$work/refused-stock.stdout" "$work/refused-auto.stdout"
printf '%s\n' 'darwin vector ops ok'
