#!/bin/sh
# The list of generic functions a library leaves beside its metadata (`shim/src/early_metadata.rs`): the crates above
# share its functions as they do with rustc's own list, through edits too, and a library that fails holds nobody up.
set -eu
driver="$(cd "$(dirname "$1")" && pwd)/zrust"
work=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$work"' EXIT
unset RUSTFLAGS CARGO_ENCODED_RUSTFLAGS RUSTC_WRAPPER ZRUST_CARGO_PROFILE ZRUST_DEV_UNIT ZRUST_OBJECT_CACHE ZRUST_CARGO_SETS ZRUST_GENERICS_IN_METADATA
export CARGO_HOME="$work/home" CARGO_INCREMENTAL=1 CARGO_NET_OFFLINE=true ZRUST_BACKEND_AUDIT=1
mkdir "$work/app" && cd "$work/app"
package() {
    mkdir -p "$1/src"
    printf '[package]\nname="%s"\nversion="0.1.0"\nedition="2024"\n[dependencies]\n' "$1" >"$1/Cargo.toml"
    shift
    for dep; do echo "$dep={path=\"../$dep\"}"; done >"$work/deps"
}
printf '[workspace]\nmembers=["low","mid","top"]\nresolver="2"\n' >Cargo.toml
package low
package mid low && cat "$work/deps" >>mid/Cargo.toml
package top low mid && cat "$work/deps" >>top/Cargo.toml
# `low` and `mid` each compile a `twice` that a crate above wants as well; constants and types of each crate are in
# the arguments of the functions.
low() {
    cat >low/src/lib.rs <<RS
pub struct Boxed<T>(pub Vec<T>);
impl<T: Clone> Boxed<T> {
    pub fn twice(&self) -> Vec<T> { self.0.iter().chain(self.0.iter()).cloned().collect() }
}
pub struct Sized<const N: usize, const NAME: char>;
impl<const N: usize, const NAME: char> Sized<N, NAME> { pub fn say(&self) -> String { format!("{NAME}{N}") } }
pub fn low() -> usize { Boxed(vec![1u8, 2]).twice().len() + Sized::<7, 'x'>.say().len() $1 }
RS
}
low ''
cat >mid/src/lib.rs <<'RS'
#[derive(Clone)]
pub struct Own(pub u32);
pub fn mid() -> usize { low::Boxed(vec![1u8]).twice().len() + low::Boxed(vec![Own(1)]).twice().len() + low::Boxed(vec![String::new()]).twice().len() }
RS
cat >top/src/main.rs <<'RS'
fn main() {
    let own: u32 = low::Boxed(vec![mid::Own(4)]).twice().iter().map(|own| own.0).sum();
    println!("{} {} {own} {} {}", low::low(), mid::mid(), low::Boxed(vec![3u8]).twice().len(), low::Boxed(vec![String::new()]).twice().len());
}
RS
# A library that waits for another for ever is a failure and no hang.
invoke() { perl -e 'alarm 120; exec @ARGV' "$driver" cargo "$@" >"$work/out" 2>"$work/log"; }
run() {
    invoke run || { cat "$work/log" >&2; exit 1; }
    if [ "$(cat "$work/out")" != "$1" ]; then echo "printed '$(cat "$work/out")', expected '$1'" >&2; exit 1; fi
    if grep -Eq 'llvm_(compile|helpers|load|inspect|version)=[1-9]' "$work/log"; then echo "LLVM ran" >&2; exit 1; fi
}
# What each library and the program define, by the crate's name.
defined() {
    for crate in low mid top; do
        find "$CARGO_TARGET_DIR" -path "*/build/$crate/*" \( -name '*.rlib' -o -path '*.jit/*.o' \) -exec nm -U {} + 2>/dev/null |
            sed -n "s/^[0-9a-f]* [A-Za-z] \(_.*\)/$crate \1/p"
    done | sort
}
lists() { find "$CARGO_TARGET_DIR" -name '*.zrgenerics' -size +0 | wc -l | tr -d ' '; }

export CARGO_TARGET_DIR="$work/rustc" ZRUST_GENERICS_IN_METADATA=1
run '6 6 8 2 2'
unset ZRUST_GENERICS_IN_METADATA
test "$(lists)" = 0
defined >"$work/expected"
grep -q twice "$work/expected"
export CARGO_TARGET_DIR="$work/zrust"
run '6 6 8 2 2'
test "$(lists)" = 2
defined >"$work/found"
diff "$work/expected" "$work/found"

# The functions of `low` grow by one that `mid` had compiled itself, and shrink again. rustc's incremental session
# knows nothing of the list. `mid` and `top` are not edited.
once() {
    count=$(defined | grep 'twice' | grep -c 'String')
    if [ "$count" != 1 ]; then echo "$count functions for String, expected 1 in $1" >&2; defined | grep twice >&2; exit 1; fi
    if ! defined | grep 'twice' | grep 'String' | grep -q "^$1 "; then echo "the function for String is not in $1" >&2; exit 1; fi
}
once mid
low '+ Boxed(vec![String::new()]).twice().len()'
run '8 6 8 2 2'
once low
low ''
run '6 6 8 2 2'
once mid

# An error that only compiling a function finds comes after the metadata, when the crates above may already wait.
echo 'struct Bad<T>(T); impl<T> Bad<T> { const C: () = assert!(size_of::<T>() > 100, "late"); fn go() { Self::C } } pub fn bad() { Bad::<u8>::go() }' >>low/src/lib.rs
if invoke build; then echo "the error was missed" >&2; exit 1; fi
grep -q 'late' "$work/log"
grep -q 'could not compile `low`' "$work/log"
if grep -q 'internal compiler error' "$work/log"; then cat "$work/log" >&2; exit 1; fi
low ''
run '6 6 8 2 2'
echo 'lists of generic functions ok'
