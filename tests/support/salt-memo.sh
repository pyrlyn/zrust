#!/bin/sh
# A remembered salt stands in for loading LLVM and hashing the executable only while neither the files it came from
# nor the environment that decides which LLVM is loaded have changed.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_CODEGEN_THREADS=1 ZRUST_BACKEND_AUDIT=1
unset ZRUST_ZJIT_VERBOSE ZRUST_OBJECT_CACHE ZRUST_BACKEND ZRUST_ZRMIR_ONLY
# A copy of the installed layout, whose files this test replaces.
mkdir -p "$work/prefix/bin" "$work/prefix/lib"
cp "$codegen" "$work/prefix/bin/zrust-codegen"
cp "$(dirname "$codegen")"/../lib/libzrust_codegen_llvm.* "$work/prefix/lib/"
codegen=$work/prefix/bin/zrust-codegen
library=$(ls "$work"/prefix/lib/libzrust_codegen_llvm.*)
# Hold mtime in the future until the cold and warm probes finish. Under
# load the dump alone can take longer than the two-second safety margin.
unsettled() { touch -m -t 209901010000 "$library"; }
settle() { touch -m "$library"; sleep 3; }
unsettled
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 --out-dir "$work"
export ZRUST_OBJECT_CACHE="$work/cache" ZRUST_BACKEND=auto
fallback=
for module in "$work"/*.zrmir; do
    "$codegen" --in "$module" --out "$work/cold.o" 2>"$work/run.log"
    if grep -q 'llvm_compile=1' "$work/run.log"; then
        fallback=$module
        break
    fi
done
test -n "$fallback"
audit() { grep '^zrust-backend-audit-v1:' "$work/run.log" | sed 's/.* cache=/cache=/'; }
run() { "$@" "$codegen" --in "$fallback" --out "$work/warm.o" 2>"$work/run.log"; cmp "$work/cold.o" "$work/warm.o"; audit; }
loads='cache=1 llvm_load=1 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=1'
recalls='cache=1 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0'
# Files changed within the last two seconds are not trusted to a stat: nothing is remembered from them.
test "$(run env)" = "$loads"
test "$(run env)" = "$loads"
settle
test "$(run env)" = "$loads"
test "$(run env)" = "$recalls"
# A DYLD_ variable can make dyld load another LLVM.
test "$(run env DYLD_FALLBACK_LIBRARY_PATH="$work")" = "$loads"
test "$(run env)" = "$recalls"
# The same bytes in a new file are another stamp: loaded again, then remembered again once settled.
cp "$library" "$work/library" && mv "$work/library" "$library"
unsettled
test "$(run env)" = "$loads"
settle
test "$(run env)" = "$loads"
test "$(run env)" = "$recalls"
# Another executable is another salt: the module is lowered again rather than taken under the old one's name.
codesign -f -s - -i zrust-codegen-salt-memo-test "$codegen" 2>/dev/null
test "$(run env)" = 'cache=0 llvm_load=1 llvm_compile=1 llvm_helpers=0 llvm_inspect=0 llvm_version=1'
printf '%s\n' 'salt memo ok'
