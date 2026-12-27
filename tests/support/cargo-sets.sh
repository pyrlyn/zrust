#!/bin/sh
# Prepared sets of Cargo units: what an empty target directory takes from one, and everything that must miss.
# Compilations are counted from the shim's live file: Cargo replays the stderr of fresh units.
set -eu
driver="$(cd "$(dirname "$1")" && pwd)/zrust"
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC_WRAPPER ZRUST_CARGO_PROFILE ZRUST_DEV_UNIT ZRUST_OBJECT_CACHE DEP_INPUT
export CARGO_HOME="$work/home" CARGO_INCREMENTAL=1 CARGO_NET_OFFLINE=true
export ZRUST_BACKEND_AUDIT=1 ZRUST_CACHE_VERBOSE="$work/live" ZRUST_CARGO_SETS="$work/sets"
# Sessions of the program in a set continue only under `always`. Unset, a cold `zrust cargo` uses `auto`.
export ZRUST_INCREMENTAL=always
export CARGO_TARGET_DIR="$work/output"
app="$work/app"
# External packages, as a registry delivers them, with a build script that reads a variable: a proc macro, which makes
# the value a string, and a library that uses it.
vendor() {
    mkdir -p "$work/vendor/$1/src"
    printf '[package]\nname="%s"\nversion="%s"\nedition="2024"\n[features]\nextra=[]\n%s\n' "$1" "$2" "$3" >"$work/vendor/$1/Cargo.toml"
    echo '{"files":{}}' >"$work/vendor/$1/.cargo-checksum.json"
    cat >"$work/vendor/$1/build.rs" <<'RS'
fn main() {
    println!("cargo:rerun-if-env-changed=DEP_INPUT");
    // An input of the set that changes while Cargo builds.
    if let Ok(path) = std::env::var("DEP_TOUCHES") {
        use std::io::Write;
        std::fs::File::options().append(true).open(path).unwrap().write_all(b"\n# touched\n").unwrap();
    }
    println!("cargo:rustc-env=DEP_VALUE={}", std::env::var("DEP_INPUT").unwrap_or("1".into()));
    // A library in name only, which an install must not try to load.
    std::fs::write(format!("{}/empty.dylib", std::env::var("OUT_DIR").unwrap()), "").unwrap();
}
RS
}
uses_mac='[dependencies]
mac="1"'
vendor mac 1.0.0 '[lib]
proc-macro=true'
vendor dep 1.0.0 "$uses_mac"
echo '#[proc_macro] pub fn value(_: proc_macro::TokenStream) -> proc_macro::TokenStream { format!("{:?}", env!("DEP_VALUE")).parse().unwrap() }' >"$work/vendor/mac/src/lib.rs"
echo 'pub fn value() -> String { assert_eq!(mac::value!(), env!("DEP_VALUE")); format!("{}{}", mac::value!(), if cfg!(feature = "extra") { "x" } else { "" }) }' >"$work/vendor/dep/src/lib.rs"
checkout() {
    rm -rf "$app" "$work/output"
    mkdir -p "$app/src" "$app/util/src" "$app/.cargo"
    printf '[source.crates-io]\nreplace-with="v"\n[source.v]\ndirectory="%s/vendor"\n' "$work" >"$app/.cargo/config.toml"
    printf '[workspace]\nmembers=["util"]\n[package]\nname="app"\nversion="0.1.0"\nedition="2024"\n[features]\nextra=["dep/extra"]\n[dependencies]\ndep="1"\nutil={path="util"}\n' >"$app/Cargo.toml"
    printf '[package]\nname="util"\nversion="0.1.0"\nedition="2024"\n' >"$app/util/Cargo.toml"
    echo 'pub fn util() -> &'"'static"' str { "util" }' >"$app/util/src/lib.rs"
    echo 'fn main() { println!("app {} {}", dep::value(), util::util()) }' >"$app/src/main.rs"
    cd "$app"
    cargo generate-lockfile 2>/dev/null
}
invoke() {
    : >"$work/live"
    "$driver" cargo "$@" >"$work/out" 2>"$work/log" || { cat "$work/log" >&2; exit 1; }
}
# The crates compiled live by the last call, in one sorted line.
compiled() { sed -n 's/^zrust: \([a-z_]*\): reused.*/\1/p' "$work/live" | sort | tr '\n' ' '; }
expect() {
    if [ "$(compiled)" != "$1" ]; then echo "compiled '$(compiled)', expected '$1'" >&2; cat "$work/log" >&2; exit 1; fi
    if ! grep -qx "$2" "$work/out"; then echo "printed '$(cat "$work/out")', expected '$2'" >&2; exit 1; fi
    if grep -Eq 'llvm_(compile|helpers|load|inspect|version)=[1-9]' "$work/log"; then echo "LLVM ran" >&2; exit 1; fi
}
says() { if ! grep -q "$1" "$work/log"; then echo "no '$1' in:" >&2; cat "$work/log" >&2; exit 1; fi }
everything="app build_script_build build_script_build dep mac util "

checkout
invoke run
says 'no prepared Cargo set: cannot open the store'
expect "$everything" 'app 1 util'
invoke prepare
says 'prepared Cargo set .* units'
if find "$work/sets" -path '*/build/*' \( -name 'libapp*' -o -name 'app*' \) | grep -q .; then echo "the program is in the set" >&2; exit 1; fi
if find "$work/sets" -path '*/incremental/*' -name 'util-*' | grep -q .; then echo "a library has a session in the set" >&2; exit 1; fi

# A new checkout and an empty target: Cargo confirms the dependencies and compiles the program alone.
checkout
invoke run
says 'prepared Cargo set .* files in'
expect "app " 'app 1 util'
# Nothing in the program changed since the session in the set: all of its objects are taken.
if ! grep -Eq '^zrust: app: reused ([0-9]+) of \1 ' "$work/live"; then echo "the session was not continued:" >&2; cat "$work/live" >&2; exit 1; fi
invoke run
expect "" 'app 1 util'

# An edited program continues the session too: one function is new, the others are not compiled again.
checkout
echo 'fn same() -> u8 { 7 } fn main() { println!("changed {} {} {}", dep::value(), util::util(), same()) }' >src/main.rs
invoke run
expect "app " 'changed 1 util 7'
if ! grep -Eq '^zrust: app: reused [1-9]' "$work/live"; then echo "the edit did not continue the session:" >&2; cat "$work/live" >&2; exit 1; fi

# Objects of the session are links into the store. Edits that follow in the same target replace them there, and a later
# checkout finds every stored file as it was.
echo 'fn same() -> u8 { 8 } fn main() { println!("again {} {} {}", dep::value(), util::util(), same()) }' >src/main.rs
invoke run
expect "app " 'again 1 util 8'
checkout
invoke run
says 'prepared Cargo set .* files in'
expect "app " 'app 1 util'

# The same set under changed sources: what changed and what depends on it is compiled.
checkout
echo 'pub fn util() -> &'"'static"' str { "edited" }' >util/src/lib.rs
invoke run
expect "app util " 'app 1 edited'

# An input of build scripts that only Cargo knows of. The library and the proc macro built again were links into the
# store, and the checkout after them finds every stored file as it was.
checkout
export DEP_INPUT=2
invoke run
says 'prepared Cargo set .* files in'
expect "app dep mac " 'app 2 util'
unset DEP_INPUT
checkout
invoke run
says 'prepared Cargo set .* files in'
expect "app " 'app 1 util'

# Misses that are named.
checkout
invoke run --features extra
says 'changed since the closest set: features'
expect "$everything" 'app 1x util'
checkout
export RUSTFLAGS='--cfg other'
invoke run
says 'changed since the closest set: \$RUSTFLAGS'
expect "$everything" 'app 1 util'
unset RUSTFLAGS
checkout
mkdir "$work/sdk"
export SDKROOT="$work/sdk"
says_sdk() { "$driver" cargo build >"$work/out" 2>"$work/log" || true; says 'changed since the closest set:.*SDKROOT'; }
says_sdk
unset SDKROOT
checkout
cp -R "$(dirname "$driver")/.." "$work/other"
: >"$work/live"
"$work/other/bin/zrust" cargo run >"$work/out" 2>"$work/log"
says 'changed since the closest set: the toolchain, the backend or ZRust itself'
expect "$everything" 'app 1 util'
vendor dep 1.0.1 "$uses_mac"
checkout
invoke run
says 'changed since the closest set: Cargo.lock'
expect "$everything" 'app 1 util'
vendor dep 1.0.0 "$uses_mac"

# An artifact of the LLVM backend in place of a stored one is no hit: the set is put aside.
checkout
ZRUST_BACKEND=llvm RUSTC="$driver-rustc" cargo build --target aarch64-apple-darwin 2>"$work/log"
other=$(find "$work/output/aarch64-apple-darwin" -name 'libdep*.rlib' | head -1)
stored=$(find "$work/sets" -name 'libdep*.rlib')
cat "$other" >"$stored"
checkout
invoke run
says 'is not what was stored'
expect "$everything" 'app 1 util'
test -d "$work"/sets/*.rejected
checkout
invoke run
says 'no prepared Cargo set: the store has no set'

# A set is found by its inputs. Units built while those change belong to neither state of them, so nothing is kept.
checkout
if DEP_TOUCHES="$app/Cargo.lock" "$driver" cargo prepare >"$work/out" 2>"$work/log"; then echo "a set of two states was kept" >&2; exit 1; fi
says 'cannot prepare a Cargo set: Cargo.lock changed during the build'
checkout
invoke run
says 'no prepared Cargo set: the store has no set'

# Third-party units only, and no session of the workspace.
rm -rf "$work"/sets/*.rejected
invoke prepare --external
if find "$work/sets" -name incremental | grep -q .; then echo "a session is in a set of third-party units" >&2; exit 1; fi
checkout
invoke run
expect "app util " 'app 1 util'
echo 'prepared Cargo sets ok'
