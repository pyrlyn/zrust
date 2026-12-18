#!/bin/sh
# Exercise real Cargo freshness decisions. Replaying old stderr is not a
# compiler invocation, so count live calls via the shim's separate file.
set -eu
driver="$(cd "$(dirname "$1")" && pwd)/zrust"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$2" "$work/refuse.rs"
cd "$work"
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC_WRAPPER ZRUST_CARGO_PROFILE ZRUST_DEV_UNIT
export CARGO_HOME="$work/home" CARGO_TARGET_DIR="$work/output" CARGO_INCREMENTAL=1
export ZRUST_BACKEND_AUDIT=1 ZRUST_CACHE_VERBOSE="$work/live" ZRUST_OBJECT_CACHE="$work/cache"
mkdir src
printf '[package]\nname="probe"\nversion="0.1.0"\nedition="2024"\n' >Cargo.toml
echo 'fn main() { println!("cargo:rerun-if-changed=build.rs"); }' >build.rs
echo 'pub fn value() -> i32 { 42 }' >src/lib.rs
echo 'fn main() { println!("{}", probe::value()) }' >src/main.rs
invoke() {
    : >live
    "$driver" cargo "$@" --offline >out 2>log || { cat log >&2; exit 1; }
}
# A valid LLVM build in the same target root must not satisfy strict dev.
ZRUST_BACKEND=llvm RUSTC="$driver-rustc" cargo build --offline
invoke run
grep -qx 42 out
test -s live
launcher=$(find output -path '*/aarch64-apple-darwin/debug/probe' -type f)
grep -q '^# Written by zrust-jit-ld' "$launcher"
if grep -Eq 'llvm_(compile|helpers|load|inspect|version)=[1-9]' log; then exit 1; fi
invoke run
test ! -s live
grep -qx 42 out
echo 'pub fn value() -> i32 { 43 }' >src/lib.rs
invoke run
test -s live
grep -qx 43 out
invoke test --lib --tests
grep -q 'test result: ok' out
# A test under the runner starts another program under it, which has to be that program and not the test again.
mkdir tests
cat >tests/starts.rs <<'EOF'
use std::process::Command;
#[test]
fn starts_the_binary() {
    let out = Command::new(env!("CARGO_BIN_EXE_probe")).arg("--no-flag-of-a-test").output().unwrap();
    assert_eq!(String::from_utf8(out.stdout).unwrap(), "43\n");
}
#[test]
fn starts_itself() {
    if std::env::var_os("STARTED").is_some() { return; }
    let itself = std::env::current_exe().unwrap();
    let out = Command::new(itself).args(["--exact", "starts_itself"]).env("STARTED", "1").output().unwrap();
    assert!(String::from_utf8(out.stdout).unwrap().contains("1 passed"));
}
EOF
invoke test --test starts
grep -q 'test result: ok. 2 passed' out
invoke run --release
grep -qx 43 out
grep -q 'native=0 .*llvm_compile=[1-9]' log
invoke bench --no-run
grep -q 'native=0 .*llvm_compile=[1-9]' log
if find output/release -name '*.jit' | grep -q .; then exit 1; fi
cp refuse.rs src/main.rs
if "$driver" cargo build --offline >out 2>log; then exit 1; fi
grep -q 'not supported by zjit' log
echo 'native Cargo profiles ok'
