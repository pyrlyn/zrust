#!/bin/sh
# Independent Clang C ABI oracle, Rust caller and callee in both directions.
set -eu
driver=$1
c_source=$2
rust_source=$3
llvm_bin=$4
work=$(mktemp -d)
stage='compile the C fixture'
stage_log=
cleanup() {
    status=$?
    if [ "$status" -ne 0 ]; then
        printf 'darwin packed named ABI failed: %s (exit %s)\n' "$stage" "$status"
        if [ -n "$stage_log" ] && [ -s "$stage_log" ]; then tail -n 10 "$stage_log" || :; fi
    fi
    rm -rf "$work" || :
    exit "$status"
}
trap cleanup EXIT
export ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
clang="$llvm_bin/clang"
if [ ! -x "$clang" ]; then clang=$(xcrun --find clang); fi
"$clang" -target arm64-apple-macosx11.0.0 -O2 -Wall -Werror -c "$c_source" -o "$work/probe.o"
for mode in stock native; do
    stage="packed named $mode"
    stage_log="$work/$mode.log"
    if [ "$mode" = stock ]; then
        rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/$mode"
    else
        ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 -Clink-arg="$work/probe.o" -o "$work/$mode" 2>"$work/native.log"
        grep -Fxq 'zrust-backend-audit-v1: success=1 units=2 native=2 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/native.log"
    fi
    "$work/$mode" >"$work/$mode.stdout"
done
stage='compare packed named stock and native output'
stage_log=
cmp "$work/stock.stdout" "$work/native.stdout"
# zjit returns at most two registers; a C struct of three floats comes back in three.
stage='three-register stock control'
rustup run nightly-2026-11-24 rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-stock"
"$work/three-stock" >"$work/three-stock.stdout"
stage='three-register strict refusal'
stage_log="$work/three-native.log"
if ZRUST_BACKEND=zjit "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-native" 2>"$work/three-native.log"; then
    echo 'strict accepted a result in three registers' >&2; exit 1
fi
grep -q 'a value returned in 3 registers' "$work/three-native.log"
stage='three-register auto comparison'
stage_log="$work/three-auto.log"
ZRUST_BACKEND=auto "$driver" rustc "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg with_three_results -Clink-arg="$work/probe.o" -o "$work/three-auto" 2>"$work/three-auto.log"
grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/three-auto.log"
"$work/three-auto" >"$work/three-auto.stdout"
cmp "$work/three-stock.stdout" "$work/three-auto.stdout"
# Exercise the four-register return separately at the Rust call site and the
# Rust definition; one refusal must not mask a misclassification of the other.
hfa4_compile() {
    result=$1
    shift
    "$@" "$rust_source" --edition=2024 -Ccodegen-units=1 -Copt-level=0 --cfg "$cfg" -Clink-arg="$work/probe.o" -o "$result"
}
for direction in from_clang from_rust; do
    cfg=with_hfa4_$direction
    stage="$direction stock oracle"
    stage_log="$work/hfa4-stock.stderr"
    printf '%s\n' 'packed named stack ABI ok' \
        "hfa4 $direction 3ff4000000000000 4006000000000000 c004000000000000 4022800000000000" >"$work/hfa4.expected"
    hfa4_compile "$work/hfa4-stock" rustup run nightly-2026-11-24 rustc
    "$work/hfa4-stock" >"$work/hfa4-stock.stdout" 2>"$work/hfa4-stock.stderr"
    cmp "$work/hfa4.expected" "$work/hfa4-stock.stdout"
    test ! -s "$work/hfa4-stock.stderr"

    stage="$direction strict refusal and audit"
    stage_log="$work/hfa4-native.log"
    if hfa4_compile "$work/hfa4-native" env ZRUST_BACKEND=zjit "$driver" rustc 2>"$work/hfa4-native.log"; then
        echo "strict accepted a four-register HFA return ($direction)" >&2; exit 1
    fi
    grep -q 'a value returned in 4 registers' "$work/hfa4-native.log"
    # rustc indents the audit when it includes failed codegen output in its diagnostic.
    awk '
        /^[[:blank:]]*zrust-backend-audit-v1:/ {
            if ($0 ~ /^[[:blank:]]*zrust-backend-audit-v1: success=0 /) refused++
            if ($0 !~ / cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0$/) bad=1
        }
        END { exit !(refused && !bad) }
    ' "$work/hfa4-native.log"

    stage="$direction auto fallback and comparison"
    stage_log="$work/hfa4-auto.log"
    hfa4_compile "$work/hfa4-auto" env ZRUST_BACKEND=auto ZRUST_ZJIT_VERBOSE=1 "$driver" rustc 2>"$work/hfa4-auto.log"
    grep -q 'LLVM, zjit refused it: .*a value returned in 4 registers' "$work/hfa4-auto.log"
    grep -Eq 'zrust-backend-audit-v1: success=1 .*llvm_compile=[1-9]' "$work/hfa4-auto.log"
    "$work/hfa4-auto" >"$work/hfa4-auto.stdout" 2>"$work/hfa4-auto.stderr"
    cmp "$work/hfa4-stock.stdout" "$work/hfa4-auto.stdout"
    cmp "$work/hfa4-stock.stderr" "$work/hfa4-auto.stderr"
done
printf '%s\n' 'darwin packed named ABI ok'
