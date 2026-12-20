#!/bin/sh
# Real stock vs native object flags, actual dead_strip and real proc-macro loading.
set -eu
driver=$1
static_source=$2
macro_source=$3
consumer_source=$4
llvm_bin=$5
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
clang=$(xcrun --find clang)
sdk=$(xcrun --sdk macosx --show-sdk-path)
nm="$llvm_bin/llvm-nm"
flags='--crate-type=lib --emit=obj -Ccodegen-units=1 -Copt-level=0 --edition=2024'
# flags are fixed words, not user input.
rustup run nightly-2026-11-24 rustc "$static_source" $flags -o "$work/stock.o"
"$driver" rustc "$static_source" $flags -o "$work/native.o" 2>"$work/native.log"
# The shim writes the actual codegen-unit object beside the requested output.
cp "$work"/native.*.rcgu.o "$work/native.o"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/native.log"

printf '%s\n' 'int main(void) { return 0; }' >"$work/main.c"
"$clang" -isysroot "$sdk" -target arm64-apple-macosx11.0.0 -c "$work/main.c" -o "$work/main.o"
for provider in stock native; do
    "$nm" -m "$work/$provider.o" >"$work/$provider.symbols"
    # Exact stock/no-dead-strip symbol set; no compiler-used or ordinary approximation.
    grep -E '\[no dead strip\].*_ZRUST_KEEP_LINKER$' "$work/$provider.symbols"
    grep -E '\[no dead strip\].*_ZRUST_KEEP_POINTER$' "$work/$provider.symbols"
    grep -q '_ZRUST_KEEP_COMPILER$' "$work/$provider.symbols"
    grep -q '_ZRUST_KEEP_ORDINARY$' "$work/$provider.symbols"
    if grep -E '\[no dead strip\].*_ZRUST_KEEP_(COMPILER|ORDINARY|DEP)$' "$work/$provider.symbols"; then
        printf '%s\n' "unexpected no-dead-strip symbol in $provider object" >&2
        exit 1
    else
        test "$?" -eq 1
    fi
    "$clang" -isysroot "$sdk" -target arm64-apple-macosx11.0.0 "$work/main.o" "$work/$provider.o" -Wl,-dead_strip -Wl,-exported_symbol,_main -o "$work/$provider"
    "$work/$provider"
    "$nm" "$work/$provider" >"$work/$provider.linked"
    grep -q '_ZRUST_KEEP_LINKER$' "$work/$provider.linked"
    grep -q '_ZRUST_KEEP_POINTER$' "$work/$provider.linked"
    grep -q '_ZRUST_KEEP_DEP$' "$work/$provider.linked"
    if grep -E '_ZRUST_KEEP_(COMPILER|ORDINARY)$' "$work/$provider.linked"; then
        printf '%s\n' "unexpected retained symbol in $provider executable" >&2
        exit 1
    else
        test "$?" -eq 1
    fi
done

# Real proc-macro registration, compiled without any LLVM request and consumed by pinned stock rustc.
macro_flags='--crate-type=proc-macro --crate-name=zrust_keep_macro -Ccodegen-units=1 -Copt-level=0 --edition=2024'
rustup run nightly-2026-11-24 rustc "$macro_source" $macro_flags -o "$work/libstock.dylib"
"$driver" rustc "$macro_source" $macro_flags -o "$work/libnative.dylib" 2>"$work/macro.log"
python3 scripts/backend_audit.py --require-native <"$work/macro.log"
for provider in stock native; do
    "$nm" -m "$work/lib$provider.dylib" | grep -E 'external.*___rustc_proc_macro_decls_'
    rustup run nightly-2026-11-24 rustc "$consumer_source" --edition=2024 --extern "zrust_keep_macro=$work/lib$provider.dylib" -o "$work/$provider-consumer"
    "$work/$provider-consumer" >"$work/$provider.stdout"
    grep -Fxq 'proc macro retained ok' "$work/$provider.stdout"
done
cmp "$work/stock.stdout" "$work/native.stdout"
printf '%s\n' 'native Mach-O linker retention ok'
