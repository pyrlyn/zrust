#!/bin/bash
# codegen-grow.sh <shim> <zrust-codegen> <directory to create>
#
# Under ZRUST_CODEGEN_GROW=1 a crate that started its code generator with one thread takes the jobserver tokens that
# free up while it compiles, a thread more for each, and gives every one back. The jobserver here has no free token
# until the code generator starts, then three. The program must print what it prints without growth, the code
# generator must have been told it may grow, and the jobserver must hold its three tokens again at the end.
set -eu
shim=$1 codegen=$2 dir=$3
mkdir -p "$dir"
rm -f "$dir/jobs" "$dir/args"
source="$dir/grow.rs"
{
    for k in 0 1 2 3 4 5 6 7; do
        echo "mod m$k { pub fn f(x: u64) -> u64 { (0..x).map(|i| i * 3 + $k).sum() } }"
    done
    echo 'fn main() { println!("{}", m0::f(10) + m1::f(10) + m2::f(10) + m3::f(10) + m4::f(10) + m5::f(10) + m6::f(10) + m7::f(10)); }'
} > "$source"

mkfifo "$dir/jobs"
exec 3<>"$dir/jobs"
cat > "$dir/codegen" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >> "$dir/args"
printf '+++' > "$dir/jobs"
exec "$codegen" "\$@"
EOF
chmod +x "$dir/codegen"

compile() {
    # rustup takes the pinned nightly from rust-toolchain.toml above the working directory.
    MAKEFLAGS="-j4 --jobserver-auth=3,3" CARGO_MAKEFLAGS="-j4 --jobserver-auth=3,3" ZRUST_CODEGEN="$dir/codegen" \
        rustc -Zcodegen-backend="$shim" -Ccodegen-units=8 "$source" -o "$1"
}
ZRUST_CODEGEN_GROW=1 compile "$dir/grown"
grown=$("$dir/grown")
grep -q -- '^--threads 1 --stdin .*--threads-max [2-9]' "$dir/args" || { echo "not told to grow:" >&2; cat "$dir/args" >&2; exit 1; }
tokens() {
    python3 -c 'import fcntl, os; fcntl.fcntl(3, fcntl.F_SETFL, os.O_NONBLOCK); print(len(os.read(3, 64)))'
}
back=$(tokens)
[ "$back" = 3 ] || { echo "the jobserver holds $back tokens, not 3" >&2; exit 1; }

: > "$dir/args"
ZRUST_CODEGEN_THREADS=1 compile "$dir/plain"
plain=$("$dir/plain")
tokens > /dev/null
[ "$grown" = 1360 ] && [ "$plain" = 1360 ] || { echo "grown printed $grown, plain $plain, not 1360" >&2; exit 1; }
echo "grew and gave back 3 tokens"
