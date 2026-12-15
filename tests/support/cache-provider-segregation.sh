#!/bin/sh
# A cached auto fallback object must never turn an unsupported strict input into a hit.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_CODEGEN_THREADS=1 ZRUST_BACKEND_AUDIT=1
unset ZRUST_ZJIT_VERBOSE ZRUST_OBJECT_CACHE ZRUST_BACKEND ZRUST_ZRMIR_ONLY
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 --out-dir "$work"
export ZRUST_OBJECT_CACHE="$work/cache"
fallback=
for module in "$work"/*.zrmir; do
    ZRUST_BACKEND=auto "$codegen" --in "$module" --out "$work/auto.o" 2>"$work/auto.log"
    if grep -q 'llvm_compile=1' "$work/auto.log"; then
        fallback=$module
        break
    fi
done
test -n "$fallback"
# The refusal leaves one mark, so that a warm build skips the native turn it would only lose again.
marks() { grep -rlF 'zrust-object-cache-llvm-mark' "$work/cache" | wc -l | tr -d ' '; }
test "$(marks)" = 1
ZRUST_BACKEND=auto "$codegen" --in "$fallback" --out "$work/auto-warm.o" 2>"$work/auto-warm.log"
# The hit loads LLVM for the salt of its entry, unless that salt is remembered (macOS, once the installed files have
# settled: `tests/support/salt-memo.sh` proves when).
loaded='llvm_load=1 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=1'
recalled='llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0'
warm=$(grep '^zrust-backend-audit-v1:' "$work/auto-warm.log")
case $(uname -s):$warm in
"Darwin:zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 $recalled") ;;
*":zrust-backend-audit-v1: success=1 units=1 native=0 cache=1 $loaded") ;;
*) echo "unexpected warm fallback hit: $warm" >&2; exit 1 ;;
esac
cmp "$work/auto.o" "$work/auto-warm.o"
test "$(marks)" = 1
# A mark without its LLVM object (trimmed, say) is a miss that LLVM compiles again, to the same object.
find "$work/cache" -name '*.o' -type f | while read -r entry; do
    grep -qF 'zrust-object-cache-llvm-mark' "$entry" || rm "$entry"
done
ZRUST_BACKEND=auto "$codegen" --in "$fallback" --out "$work/auto-mark.o" 2>"$work/auto-mark.log"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=0 cache=0 llvm_load=1 llvm_compile=1 llvm_helpers=0 llvm_inspect=0 llvm_version=1' "$work/auto-mark.log"
cmp "$work/auto.o" "$work/auto-mark.o"
for backend in zjit zjit-debug; do
    if ZRUST_BACKEND="$backend" "$codegen" --in "$fallback" --out "$work/strict.o" 2>"$work/strict.log"; then
        echo 'strict backend accepted a cached auto fallback' >&2
        exit 1
    fi
    grep -q 'not supported by zjit' "$work/strict.log"
    grep -Fxq 'zrust-backend-audit-v1: success=0 units=1 native=0 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/strict.log"
    test ! -s "$work/strict.o"
done
printf '%s\n' 'cache provider segregation ok'
