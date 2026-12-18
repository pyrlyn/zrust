#!/bin/sh
# Exercise real Cargo fingerprints, dynamic linkage, isolation and test selection.
set -eu
exec 2>&1
export RUSTC="$(cd "$(dirname "$1")" && pwd)/zrust-rustc"
export ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1 CARGO_INCREMENTAL=1
unset CARGO_ENCODED_RUSTFLAGS RUSTFLAGS ZRUST_CARGO_PROFILE ZRUST_OBJECT_CACHE
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CARGO_HOME="$work/home" CARGO_TARGET_DIR="$work/target"
prepare="$(cd "$(dirname "$2")" && pwd)/prepare-libtest.sh"
cd "$work"
mkdir -p src tests
printf '[package]\nname="probe"\nversion="0.1.0"\nedition="2024"\n' >Cargo.toml
echo 'pub fn answer() -> i32 { 42 }' >src/lib.rs
echo '#[test] fn selected() { assert_eq!(probe::answer(), 42); }' >tests/a.rs
cp tests/a.rs tests/b.rs
lib="$work/target/libzrust_test.dylib"
sh "$prepare" "$work/target"
if sh "$prepare" "$work/target" 2>/dev/null; then exit 1; fi
RUSTC="$(rustup which rustc)" CARGO_TARGET_DIR="$work/reference" cargo test --offline --tests -- --exact selected >ref
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic --zrust-test-dylib=$lib"
cargo test --offline --tests -- --exact selected >out
test "$(grep -c 'test selected ... ok' out)" = 2
grep '^test selected' out >actual
grep '^test selected' ref >expected
cmp expected actual
check() {
    find "$1" -type f -perm -111 \( -name 'a-*' -o -name 'b-*' \) >bins
    test "$(wc -l <bins)" -eq 2
    while read -r file; do
        otool -L "$file" >libs
        if grep -Fq "$lib" libs; then test "$2" = shared; else test "$2" = static; fi
    done <bins
}
check target/debug shared
cargo test --offline --release --tests -- --exact selected
check target/release static
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic --zrust-test-dylib=$work/missing.dylib"
if cargo test --offline --tests --no-run >out 2>&1; then exit 1; fi
grep -F 'missing.dylib' out

# The same integration test must work both in memory and with a
# symbolicated panic. A second process must not observe a stale test.
export CARGO_TARGET_DIR="$work/compact"
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic --zrust-compact-tests"
unset RUST_BACKTRACE DYLD_LIBRARY_PATH
echo '#[inline(never)] pub fn crash() { panic!("expected panic"); }' >>src/lib.rs
cat >>tests/a.rs <<'RS'
#[test]
#[should_panic(expected = "expected panic")]
fn check_trace() { probe::crash(); }
RS
cargo test --offline --tests -- --exact selected >out 2>log || { cat log; exit 1; }
grep '^test selected' out >actual
cmp expected actual
if grep -Eq 'llvm_(compile|helpers|load|inspect|version)=[1-9]' log; then exit 1; fi
launcher=$(find "$CARGO_TARGET_DIR/debug" -type f -perm -111 -name 'a-*')
grep -q '^# Written by zrust-jit-ld' "$launcher"
RUST_BACKTRACE=1 "$launcher" --exact check_trace --nocapture >trace 2>&1 || { cat trace; exit 1; }
grep -Eq '^[[:space:]]+at .*tests/a.rs:4:' trace || { cat trace; exit 1; }
grep -Eq '^[[:space:]]+at .*src/lib.rs:2:' trace || { cat trace; exit 1; }
test -z "$(find "$CARGO_TARGET_DIR" -name 'trace.*')"
echo 'pub fn answer() -> i32 { 43 }' >src/lib.rs
echo '#[test] fn selected() { assert_eq!(probe::answer(), 43); }' >tests/a.rs
cargo test --offline --test a -- --exact selected >out
grep -q '^test selected .* ok' out
cargo test --offline --release --test a --no-run 2>log
grep -q 'native=0 .*llvm_compile=[1-9]' log
test -z "$(find "$CARGO_TARGET_DIR/release" -name '*.jit')"
echo 'shared libtest ok'
