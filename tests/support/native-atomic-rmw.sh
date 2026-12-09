#!/bin/sh
# Apple arm64: exercise the generated helper object directly with the stock Rust runtime under contention.
set -eu
driver=$1
codegen=$2
source=$3
contention=$4
intrinsic=${5:-atomic_xadd}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit
export ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_BACKEND_AUDIT
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 --out-dir "$work"
unit=$(grep -l "$intrinsic" "$work"/*.zrmir)
ZRUST_BACKEND_AUDIT=1 "$codegen" --in "$unit" --out "$work/unit.o" --helpers "$work/helpers.o" 2>"$work/audit"
test -s "$work/helpers.o"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/audit"
# Stock rustc's codegen supplies the thread harness; helper calls can only resolve from the standalone object.
rustup run nightly-2026-11-24 rustc "$contention" --edition=2024 -Copt-level=2 -Clink-arg="$work/helpers.o" -o "$work/contention"
"$work/contention"
