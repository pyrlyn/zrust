#!/bin/sh
# Comments-only asm must not turn into plain copies when it can affect memory: LLVM keeps it as a barrier, and zjit
# calls a compiler fence in its place.
set -eu
driver=$1
codegen=$2
source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset ZRUST_OBJECT_CACHE ZRUST_BACKEND ZRUST_BACKEND_AUDIT
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --crate-type=lib --edition=2024 -Cpanic=abort -Ccodegen-units=1 -O --out-dir "$work" 2>"$work/dump.log" || { cat "$work/dump.log" >&2; exit 1; }
for candidate in "$work"/*.zrmir; do
    if grep -q 'barrier_with_output' "$candidate"; then
        module=$candidate
        break
    fi
done
test -n "${module:-}"
ZRUST_BACKEND=llvm "$codegen" --in "$module" --out "$work/optimized.ll" --emit=llvm-ir
grep -Fq 'asm sideeffect "", "~{memory}"' "$work/optimized.ll"
grep -Fq 'asm sideeffect "", "r,~{memory}"' "$work/optimized.ll"
grep -Fq 'store i64 11' "$work/optimized.ll"
grep -Fq 'store i64 22' "$work/optimized.ll"
# Run the backend selection with an unoptimized module so auto actually tries zjit first.
mkdir "$work/unoptimized"
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --crate-type=lib --edition=2024 -Cpanic=abort -Ccodegen-units=1 --out-dir "$work/unoptimized" 2>"$work/dump.log" || { cat "$work/dump.log" >&2; exit 1; }
module=
for candidate in "$work/unoptimized"/*.zrmir; do
    if grep -q 'barrier_with_output' "$candidate"; then
        module=$candidate
        break
    fi
done
test -n "$module"
ZRUST_BACKEND=auto ZRUST_BACKEND_AUDIT=1 "$codegen" --in "$module" --out "$work/auto.o" 2>"$work/auto.log"
grep -Fq 'llvm_compile=1' "$work/auto.log"
test -s "$work/auto.o"
# Without the atomic helpers strict zjit has no compiler barrier to emit, and must not emit an object of plain copies.
if ZRUST_BACKEND=zjit "$codegen" --in "$module" --out "$work/strict.o" 2>"$work/strict.log"; then
    echo 'strict zjit silently removed an inline assembly optimization barrier' >&2
    exit 1
fi
grep -Fq 'inline assembly optimization barrier' "$work/strict.log"
test ! -s "$work/strict.o"
# With them, the barrier is the call of the single-thread fence helper, as `compiler_fence(SeqCst)` is.
ZRUST_BACKEND=zjit "$codegen" --in "$module" --out "$work/fenced.o" --helpers "$work/helpers.o" 2>"$work/fenced.log" || { cat "$work/fenced.log" >&2; exit 1; }
fence=__zrust_atomic_singlethreadfence_seq_cst
# Undefined in the unit; defined in the helper object, weak where the LLVM provider writes it (ELF).
nm "$work/fenced.o" | grep -Eq " U _?$fence\$" || { echo "the unit does not call $fence:" >&2; nm "$work/fenced.o" >&2; exit 1; }
nm "$work/helpers.o" | grep -Eq " [TtWw] _?$fence\$" || { echo "the helper object does not define $fence:" >&2; nm "$work/helpers.o" >&2; exit 1; }
printf '%s\n' 'bare asm barrier ok'
