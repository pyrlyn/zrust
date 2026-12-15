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
mkdir target/debug/incremental/.zrust-packed
echo '// rebuild' >>src/lib.rs
if cargo test --offline --tests --no-run >out 2>&1; then exit 1; fi
grep -F 'target-sessions restore' out
rmdir target/debug/incremental/.zrust-packed
cargo test --offline --tests --no-run
cargo test --offline --release --tests -- --exact selected
check target/release static
export RUSTFLAGS="-Zunstable-options -Cprefer-dynamic --zrust-test-dylib=$work/missing.dylib"
if cargo test --offline --tests --no-run >out 2>&1; then exit 1; fi
grep -F 'missing.dylib' out
echo 'shared libtest ok'
