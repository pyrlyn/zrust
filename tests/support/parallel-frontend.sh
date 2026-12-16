#!/bin/sh
# parallel-frontend.sh <zrust-rustc>
#
# The driver gives rustc's frontend more threads for a crate it has no session of, and one thread afterwards. The
# number must show in nothing: not in the objects, not in what the next session reuses, not in the errors.
set -eu
rustc=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export ZRUST_BACKEND=zjit-debug ZRUST_DEV_UNIT=1 ZRUST_INCREMENTAL=always
fail() { echo "parallel-frontend: $*" >&2; exit 1; }

# compile <threads> <source> <directory> [arguments]
compile() {
    jobs=$1 file=$2 out=$3
    shift 3
    mkdir -p "$out"
    # An endless walk must fail the test, not hang it. `exec` keeps the alarm for rustc itself.
    perl -e 'alarm 60; exec @ARGV or die' "$rustc" --edition=2024 --crate-type=lib --crate-name=unit -Cmetadata=unit "$file" --out-dir "$out" \
        -Zunstable-options --jobs-frontend="$jobs" "$@"
}

{
    for i in $(seq 40); do
        echo "pub mod m$i {"
        echo "    use std::collections::BTreeMap;"
        echo "    pub struct S$i(pub Vec<u$((8 << (i % 4)))>);"
        echo "    impl Drop for S$i { fn drop(&mut self) { self.0.clear(); } }"
        echo "    pub fn f$i(n: usize) -> usize {"
        echo "        let mut map: BTreeMap<usize, (S$i, String)> = BTreeMap::new();"
        echo "        for k in 0..n { map.insert(k, (S$i(vec![1; k]), format!(\"{k:?}\"))); }"
        echo "        map.values().map(|(s, t)| s.0.len() + t.len()).sum::<usize>() + $i"
        echo "    }"
        echo "}"
    done
} > "$work/unit.rs"

for threads in 1 8; do
    compile $threads "$work/unit.rs" "$work/objects-$threads" --emit=obj -Ccodegen-units=16 -Csave-temps
done
count=0
for object in "$work"/objects-1/*.o; do
    cmp "$object" "$work/objects-8/$(basename "$object")" || fail "the threads changed an object"
    count=$((count + 1))
done
[ $count -gt 1 ] || fail "$count objects to compare"

export ZRUST_CACHE_VERBOSE="$work/cache"
compile 8 "$work/unit.rs" "$work/lib" --emit=link -Cincremental="$work/session"
sed -i.bak 's/+ 7$/+ 70/' "$work/unit.rs"
: > "$work/cache"
compile 1 "$work/unit.rs" "$work/lib" --emit=link -Cincremental="$work/session"
reused=$(sed -n 's/^zrust: unit: reused \([0-9]*\) of .*/\1/p' "$work/cache")
[ "${reused:-0}" -ge 39 ] || fail "one thread reused ${reused:-no} units of eight threads' session: $(cat "$work/cache")"
unset ZRUST_CACHE_VERBOSE

cat > "$work/constant.rs" <<'R'
struct Check<T>(T);
impl<T> Check<T> {
    const SMALL: () = assert!(size_of::<T>() < 4);
}
fn check<T>(_: T) {
    Check::<T>::SMALL
}
pub fn run() {
    check(1u8);
    check(1u64);
}
R
cat > "$work/endless.rs" <<'R'
struct A<T>(T);
struct B<T>(T);
fn grow<T>(n: usize) {
    if n > 0 {
        grow::<A<T>>(n - 1);
        grow::<B<T>>(n - 1);
    }
}
pub fn run() {
    grow::<u8>(3);
}
R
for source in constant endless; do
    for threads in 1 8; do
        compile $threads "$work/$source.rs" "$work/$source" --emit=link 2> "$work/$source-$threads" && fail "$source.rs compiled"
        grep '^error\|^note: the above' "$work/$source-$threads" | sort -u > "$work/$source-$threads.sorted" || true
    done
    cmp "$work/$source-1.sorted" "$work/$source-8.sorted" || { cat "$work/$source-1" "$work/$source-8" >&2; fail "the threads changed the errors of $source.rs"; }
done
grep -q 'the above error was encountered while instantiating' "$work/constant-8.sorted" || fail "no note on the instantiation"
grep -q 'recursion limit' "$work/endless-8.sorted" || fail "no error on the endless recursion"
echo "$count objects, $reused reused units and the errors are the same with eight frontend threads"
