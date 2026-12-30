#!/bin/sh
# Rebuilds after each kind of edit an incremental Cargo build has to get right, in one target: a function body, a new
# public item, the body of a generic function the program instantiates, an `#[inline]` function, a constant, a macro,
# and every edit taken back. After each build the program must print what the edited source says, and the edited crate
# must have reused units where the edit leaves them alone. With `dev` (the default) the build is strict: every unit
# must be native. With `release` it is LLVM's optimized build, where code of one crate is inlined into the other.
# Usage: edit-kinds.sh <zrust> [dev|release] [work directory]
set -eu
driver="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
audit="$(cd "$(dirname "$0")/../../scripts" && pwd)/backend_audit.py"
profile=${2:-dev}
case $profile in dev) output=debug flag= ;; release) output=release flag=--release ;; *) echo "unknown profile $profile" >&2; exit 2 ;; esac
work=${3:-$(mktemp -d)}
[ -n "${3:-}" ] || trap 'rm -rf "$work"' EXIT
mkdir -p "$work"
# Cargo and the driver run from inside the workspace, so every path handed to them must not be relative.
work=$(cd "$work" && pwd)
cd "$work"
rm -rf ws
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC_WRAPPER ZRUST_CARGO_PROFILE ZRUST_DEV_UNIT ZRUST_OBJECT_CACHE
export CARGO_HOME="$work/home" CARGO_TARGET_DIR="$work/ws/target" CARGO_INCREMENTAL=1
export ZRUST_BACKEND_AUDIT=1 ZRUST_INCREMENTAL=always ZRUST_CACHE_VERBOSE="$work/live"
mkdir -p ws/lib/src ws/app/src
cd ws
printf '[workspace]\nmembers = ["lib", "app"]\nresolver = "3"\n' >Cargo.toml
printf '[package]\nname = "edited"\nversion = "0.1.0"\nedition = "2024"\n' >lib/Cargo.toml
printf '[package]\nname = "app"\nversion = "0.1.0"\nedition = "2024"\n[dependencies]\nedited = { path = "../lib" }\n' >app/Cargo.toml
cat >lib/src/lib.rs <<'EOF'
pub const SCALE: u64 = 3;
pub fn body() -> u64 { 10 }
pub fn generic<T: Into<u64>>(x: T) -> u64 { x.into() + 1 }
#[inline]
pub fn inlined(x: u64) -> u64 { x * 2 }
#[macro_export]
macro_rules! shout { ($x:expr) => { $x + 100 } }
pub mod rest {
    pub fn a(x: u64) -> u64 { x + 1 }
    pub fn b(x: u64) -> u64 { x + 2 }
    pub fn c(x: u64) -> u64 { x + 3 }
}
EOF
cat >app/src/main.rs <<'EOF'
fn main() {
    let r = edited::rest::a(0) + edited::rest::b(0) + edited::rest::c(0);
    println!("{} {} {} {} {} {}", edited::body(), edited::generic(5u8), edited::inlined(4), edited::SCALE,
             edited::shout!(1), r);
}
EOF
cp lib/src/lib.rs lib.rs.orig
build() {
    : >"$work/live"
    "$driver" cargo build --offline $flag -p app >out 2>log || { cat log >&2; exit 1; }
    # A log without an audit line proves nothing native, so the checker refuses it as it refuses any LLVM work.
    [ "$profile" = release ] || python3 "$audit" --require-native <log >/dev/null || { cat log >&2; exit 1; }
    program=$(find target -path "*/$output/app" -type f | head -1)
    got=$("$program")
    test "$got" = "$1" || { echo "after $2: printed '$got', expected '$1'" >&2; exit 1; }
}
edit() {
    python3 - "$1" "$2" <<'PY'
import sys
from pathlib import Path
path = Path("lib/src/lib.rs")
text = path.read_text()
old, new = sys.argv[1], sys.argv[2]
assert text.count(old) == 1, old
path.write_text(text.replace(old, new))
PY
}
build "10 6 8 3 101 6" "the first build"
edit "pub fn body() -> u64 { 10 }" "pub fn body() -> u64 { 11 }"
build "11 6 8 3 101 6" "a body edit"
grep -q "zrust: edited: reused [1-9][0-9]* of" "$work/live" || { echo "a body edit reused no unit" >&2; cat "$work/live" >&2; exit 1; }
edit "pub mod rest {" "pub fn added() -> u64 { 7 }
pub mod rest {"
build "11 6 8 3 101 6" "a new public function"
edit "x.into() + 1" "x.into() + 2"
build "11 7 8 3 101 6" "a generic body edit"
edit "x * 2 }" "x * 3 }"
build "11 7 12 3 101 6" "an inline body edit"
edit "SCALE: u64 = 3" "SCALE: u64 = 4"
build "11 7 12 4 101 6" "a constant edit"
edit '$x + 100' '$x + 200'
build "11 7 12 4 201 6" "a macro edit"
cp lib.rs.orig lib/src/lib.rs
build "10 6 8 3 101 6" "every edit taken back"
echo "edit kinds ok ($profile)"
