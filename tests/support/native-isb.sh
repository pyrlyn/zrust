#!/bin/sh
# Verify the native ISB leaf in a real ZRMIR unit and keep unsupported variants/collisions refused.
set -eu
driver=$1
codegen=$2
source=$3
collision=$4
llvm_bin=$5
format=$6
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit ZRUST_BACKEND_AUDIT=1 ZRUST_CODEGEN_THREADS=1
unset ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
ZRUST_ZRMIR_ONLY=1 "$driver" rustc "$source" --edition=2024 -Ccodegen-units=1 --out-dir "$work"
unit=$(grep -l 'llvm.aarch64.isb' "$work"/*.zrmir)
"$codegen" --in "$unit" --out "$work/unit.o" 2>"$work/audit"
grep -Fxq 'zrust-backend-audit-v1: success=1 units=1 native=1 cache=0 llvm_load=0 llvm_compile=0 llvm_helpers=0 llvm_inspect=0 llvm_version=0' "$work/audit"

# Exactly one local (not exported/weak) helper, named after a private per-CGU barrier.
symbol=$("$llvm_bin/llvm-nm" "$work/unit.o" | awk '$2 == "t" && $3 ~ /__zrust_internal_isb_sy$/ {print $3}')
test -n "$symbol"
test "$(printf '%s\n' "$symbol" | wc -l | tr -d ' ')" = 1
"$llvm_bin/llvm-objdump" --disassemble-symbols="$symbol" "$work/unit.o" >"$work/disassembly"
grep -Ei 'd5033fdf.*isb' "$work/disassembly"
grep -Ei 'd65f03c0.*ret' "$work/disassembly"
"$llvm_bin/llvm-objdump" --reloc "$work/unit.o" >"$work/relocations"
grep -E '(BRANCH26|CALL26).*__zrust_internal_isb_sy' "$work/relocations"
if [ "$format" = macho ]; then
    "$llvm_bin/llvm-objdump" --macho --unwind-info "$work/unit.o" >"$work/unwind"
    grep -A2 "$symbol" "$work/unwind" | grep -Eq 'length:[[:space:]]*0x8'
    grep -A2 "$symbol" "$work/unwind" | grep -Eq 'compact encoding:[[:space:]]*0x02000000'
else
    "$llvm_bin/llvm-readobj" --sections "$work/unit.o" | grep -q '\.eh_frame'
fi

# Use the actual dumped immediate and alter only its bits; the native path must refuse other variants.
python3 - "$unit" "$work/non-sy.zrmir" <<'PY'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    obj = json.load(f)
changed = 0
def walk(item):
    global changed
    if isinstance(item, dict):
        callee = item.get("callee")
        if isinstance(callee, dict) and callee.get("llvm_intrinsic", {}).get("name") == "llvm.aarch64.isb":
            memory = item["args"][0]["constant"]["value"]["memory"]
            assert memory["bytes"].lower() == "0f000000"
            memory["bytes"] = "0e000000"
            changed += 1
        for value in item.values():
            walk(value)
    elif isinstance(item, list):
        for value in item:
            walk(value)
walk(obj)
assert changed > 0
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(obj, f, separators=(",", ":"))
PY
if "$codegen" --in "$work/non-sy.zrmir" --out "$work/non-sy.o" 2>"$work/non-sy.log"; then
    echo "accepted unsupported AArch64 ISB immediate" >&2
    exit 1
fi
grep -q 'ISB immediate other than SY (15)' "$work/non-sy.log"

# A colliding Rust source symbol must force whole-unit fallback, not bind the barrier to it.
if "$driver" rustc "$collision" --edition=2024 -Ccodegen-units=1 -o "$work/collision" 2>"$work/collision.log"; then
    echo "accepted a colliding private ISB helper symbol" >&2
    exit 1
fi
grep -q 'ISB helper name colliding with a source symbol' "$work/collision.log"
ZRUST_BACKEND=auto "$driver" rustc "$collision" --edition=2024 -Ccodegen-units=1 -o "$work/collision" 2>"$work/collision-auto.log"
test "$("$work/collision")" = 'user symbol ok'
printf '%s\n' 'native ISB object ok'
