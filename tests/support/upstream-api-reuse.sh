#!/bin/sh
# A new public item in a crate leaves the codegen units of the crates that depend on it unchanged, as stock rustc
# finds them: nothing a unit's encoding reads may depend on the public items of every crate (`visible_parent_map`).
set -eu
driver=$1
dep_source=$2
main_source=$3
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset ZRUST_OBJECT_CACHE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
export ZRUST_INCREMENTAL=always ZRUST_CACHE_VERBOSE=1
cp "$dep_source" "$work/dep.rs"
build() {
    "$driver" rustc --edition 2024 --crate-type rlib --crate-name dep -C incremental="$work/inc-dep" "$work/dep.rs" \
        -o "$work/libdep.rlib" 2>/dev/null
    "$driver" rustc --edition 2024 -C incremental="$work/inc-main" -C codegen-units=8 \
        --extern dep="$work/libdep.rlib" "$main_source" -o "$work/main" 2>"$work/main.log"
    test "$("$work/main")" = 18
    grep -o 'zrust: upstream_api_main: reused [0-9]* of [0-9]*' "$work/main.log"
}
build >/dev/null
echo 'pub fn added() {}' >>"$work/dep.rs"
reused=$(build)
test "$reused" = "zrust: upstream_api_main: reused 8 of 8" || { echo "after a new pub fn upstream: $reused" >&2; exit 1; }
echo "upstream api reuse ok"
