#!/bin/sh
# Deliberately invert assertions and optimization to detect unit-local profile guesses.
set -eu
export RUSTC="$(cd "$(dirname "$1")" && pwd)/zrust-rustc"
export ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1 CARGO_INCREMENTAL=0
unset ZRUST_OBJECT_CACHE RUSTFLAGS CARGO_ENCODED_RUSTFLAGS ZRUST_CARGO_PROFILE
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export CARGO_HOME="$work/home" CARGO_TARGET_DIR="$work/target"
cp "$2" "$work/refuse.rs"
cd "$work"
mkdir -p src dep/src
cat >Cargo.toml <<'TOML'
[package]
name="probe"
version="0.1.0"
edition="2024"
[dependencies]
dep={path="dep"}
[profile.dev]
debug-assertions=false
[profile.dev.package.dep]
opt-level=3
[profile.release]
debug-assertions=true
[profile.release.package.dep]
opt-level=0
debug-assertions=false
[profile.quick]
inherits="dev"
[profile.ship]
inherits="release"
TOML
printf '[package]\nname="dep"\nversion="0.1.0"\nedition="2024"\n' >dep/Cargo.toml
echo 'pub fn answer() -> i32 { 42 }' >dep/src/lib.rs
echo 'fn main() { println!("{}", dep::answer()) }' >src/main.rs
echo 'fn main() {}' >build.rs
check() {
    kind=$1
    shift
    CARGO_TARGET_DIR="$work/$1-$kind" cargo "$@" --offline -vv >log 2>&1 || { tail -30 log >&2; exit 1; }
    grep 'zrust-backend-audit-v1:' log >audit
    cat audit
    awk -v kind="$kind" '
    { for (i=2;i<=NF;i++) {split($i,p,"="); a[p[1]]=p[2]}
      if (a["success"]!=1 || a["units"]<1 || a["cache"]!=0) exit 1
      if (kind=="debug" && (a["units"]!=a["native"] || a["llvm_load"]!=0 || a["llvm_compile"]!=0 ||
          a["llvm_helpers"]!=0 || a["llvm_inspect"]!=0 || a["llvm_version"]!=0)) exit 1
      if (kind=="release" && (a["units"]!=a["llvm_compile"] || a["native"]!=0)) exit 1 }
    END { if (NR<3) exit 1 }' audit
}
check debug build
test "$("$work/build-debug/debug/probe")" = 42
check debug test --no-run
check release build --release
test "$("$work/build-release/release/probe")" = 42
check release bench --no-run
if cargo build --offline --profile quick >log 2>&1; then exit 1; fi
grep -q ZRUST_CARGO_PROFILE log
ZRUST_CARGO_PROFILE=quick=dev check debug build --profile quick
ZRUST_CARGO_PROFILE=ship=release check release build --profile ship
cp refuse.rs src/main.rs
if cargo build --offline >log 2>&1; then exit 1; fi
grep -q 'could not compile the crate .probe.' log
grep -q 'is not supported by zjit' log
grep -q 'success=0 .*llvm_load=0 llvm_compile=0' log
echo 'profile matrix ok'
