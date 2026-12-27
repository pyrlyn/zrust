#!/bin/sh
# deferred-mir-check.sh <zrust-rustc>
#
# Strict debug writes a library's metadata before the loop over every body (`MIR_checking`). Those bodies are still
# checked before the compilation ends, so a borrowck error fails the build. `ZRUST_MIR_CHECK_AFTER_METADATA=0` keeps
# rustc's own order, and so does a crate with an `#[expect]`, whose lints that loop emits.
set -eu
rustc=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit-debug ZRUST_INCREMENTAL=never
fail() { echo "deferred-mir-check: $*" >&2; exit 1; }

# compile <source> <out-dir> [env assignments as KEY=value ...]
compile() {
    src=$1 out=$2
    shift 2
    mkdir -p "$out"
    env "$@" perl -e 'alarm 60; exec @ARGV or die' "$rustc" --edition=2024 --crate-type=lib --crate-name=unit \
        -Cmetadata=unit -Ztime-passes "$src" --out-dir "$out"
}

cat > "$work/ok.rs" <<'R'
pub fn add(a: i32, b: i32) -> i32 { a + b }
fn helper() -> i32 { 1 }
pub fn run() -> i32 { add(helper(), 2) }
pub fn once() -> impl Iterator<Item = u8> { std::iter::once(1) }
pub fn ready() -> impl Future<Output = i32> { async { 1 } }
R

cat > "$work/bad.rs" <<'R'
pub fn used() -> i32 { 1 }
fn unused() -> String {
    let s = String::new();
    drop(s);
    s
}
R

# The broken body is public and not generic, so codegen would collect it.
cat > "$work/bad-public.rs" <<'R'
pub fn moved() -> String {
    let s = String::new();
    drop(s);
    s
}
R

cat > "$work/expect.rs" <<'R'
#![deny(warnings)]
#[expect(unused_variables)]
pub fn unread() { let x = 1; }
#[expect(unused_mut)]
pub fn unchanged() -> i32 { let mut x = 1; x }
R

first_pass() {
    # The first of generate_crate_metadata and MIR_checking in rustc's -Ztime-passes log.
    awk '
        $0 ~ /\tgenerate_crate_metadata$/ { if (!seen) { print "generate_crate_metadata"; seen=1 } }
        $0 ~ /\tMIR_checking$/ { if (!seen) { print "MIR_checking"; seen=1 } }
    ' "$1"
}

compile "$work/ok.rs" "$work/ok" >"$work/ok.out" 2>"$work/ok.log" || { cat "$work/ok.log" >&2; fail "ok.rs failed"; }
[ "$(first_pass "$work/ok.log")" = generate_crate_metadata ] || {
    cat "$work/ok.log" >&2
    fail "metadata did not precede MIR_checking: $(first_pass "$work/ok.log")"
}

if compile "$work/ok.rs" "$work/ok-eager" ZRUST_MIR_CHECK_AFTER_METADATA=0 >"$work/ok-eager.out" 2>"$work/ok-eager.log"; then
    :
else
    cat "$work/ok-eager.log" >&2
    fail "ok.rs failed with ZRUST_MIR_CHECK_AFTER_METADATA=0"
fi
[ "$(first_pass "$work/ok-eager.log")" = MIR_checking ] || {
    cat "$work/ok-eager.log" >&2
    fail "eager order was not MIR_checking first: $(first_pass "$work/ok-eager.log")"
}

for bad in bad bad-public; do
    if compile "$work/$bad.rs" "$work/$bad" >"$work/$bad.out" 2>"$work/$bad.log"; then
        cat "$work/$bad.log" >&2
        fail "$bad.rs: the borrowck error was missed"
    fi
    grep -q 'moved value' "$work/$bad.log" || { cat "$work/$bad.log" >&2; fail "$bad.rs: no move error"; }
    if grep -q 'internal compiler error' "$work/$bad.log"; then
        cat "$work/$bad.log" >&2
        fail "$bad.rs: ICE"
    fi
done
[ "$(first_pass "$work/bad.log")" = generate_crate_metadata ] || {
    cat "$work/bad.log" >&2
    fail "the error crate wrote metadata after MIR_checking: $(first_pass "$work/bad.log")"
}

compile "$work/expect.rs" "$work/expect" >"$work/expect.out" 2>"$work/expect.log" || {
    cat "$work/expect.log" >&2
    fail "a fulfilled #[expect] was reported"
}
[ "$(first_pass "$work/expect.log")" = MIR_checking ] || {
    cat "$work/expect.log" >&2
    fail "a crate with #[expect] did not keep rustc's order: $(first_pass "$work/expect.log")"
}

echo "metadata precedes MIR_checking, borrowck still fails, eager order restored, #[expect] kept"
