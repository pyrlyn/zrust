#!/bin/sh
# JIT mode with Cargo's dev-profile debug info (docs/ZJIT.md, "JIT mode"): a panic across the codegen units of an
# rlib unwinds and runs `Drop`, and LLDB stops at a source line of JIT-ed code and backtraces it with symbols.
set -eu
driver=$1
dep_source=$2
main_source=$3
bin=$(dirname "$driver")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset ZRUST_BACKEND ZRUST_OBJECT_CACHE ZRUST_ZJIT_VERBOSE ZRUST_ZRMIR_ONLY ZRUST_KEEP_ZRMIR
# The default installation has an LLVM provider. Exercise the entire
# pipeline with only the native installation available to the driver.
prefix=$work/native
mkdir -p "$prefix/bin" "$prefix/lib"
for name in zrust zrust-codegen zrust-jit zrust-jit-ld; do
    cp "$bin/$name" "$prefix/bin/"
done
cp "$bin/../lib/libzrust_shim.dylib" "$prefix/lib/"
bin=$prefix/bin
driver=$bin/zrust
otool -L "$bin/zrust-jit" "$bin/zrust-codegen" >"$work/linked"
if grep -Ei "^[[:space:]].*lib(LLVM|zrust_codegen_llvm)" "$work/linked"; then exit 1; fi
export ZRUST_BACKEND=zjit-debug ZRUST_BACKEND_AUDIT=1
# What Cargo's dev profile passes on macOS, and what JIT mode adds.
flags='--edition=2021 -Cdebuginfo=2 -Csplit-debuginfo=unpacked -Ztls-model=emulated -Cprefer-dynamic'

# flags are fixed words, not user input.
"$driver" rustc "$dep_source" $flags --crate-type=rlib --crate-name unwind_dep \
    -Ccodegen-units=16 --out-dir "$work" 2>"$work/dep.log"
"$driver" rustc "$main_source" $flags --extern "unwind_dep=$work/libunwind_dep.rlib" \
    "-Clinker=$bin/zrust-jit-ld" -o "$work/unwind_main" 2>"$work/main.log"
for log in "$work/dep.log" "$work/main.log"; do
    python3 "$(dirname "$0")/../../scripts/backend_audit.py" --require-native --expected-processes 1 <"$log" >/dev/null || {
        cat "$log" >&2
        exit 1
    }
done

# The run below stores an image, which the debugger's run must leave alone: it has no debug info.
export ZRUST_JIT_IMAGE=always
expected='drop guard
caught true'
output=$("$work/unwind_main")
if [ "$output" != "$expected" ]; then
    printf 'unexpected output of the JIT run:\n%s\n' "$output" >&2
    exit 1
fi

test -s "$work/unwind_main.jit/image"

line=$(grep -n '// breakpoint' "$dep_source" | cut -d: -f1)
# LLDB cannot run the launcher's shell; it runs the runner on the launcher instead. Launching under a debugger can
# fail on a busy machine ("attach failed"), which is no fault of JIT mode: tried up to three times.
for attempt in 1 2 3; do
    xcrun lldb -b \
        -o 'settings set plugin.jit-loader.gdb.enable on' \
        -o "breakpoint set --file $(basename "$dep_source") --line $line --move-to-nearest-code false" \
        -o run -o bt -o 'process kill' \
        -- "$bin/zrust-jit" "$work/unwind_main" >"$work/lldb.log" 2>&1 || true
    grep -q 'attach failed' "$work/lldb.log" || break
done
check() {
    if ! grep -Eq "$1" "$work/lldb.log"; then
        printf 'LLDB did not show `%s`:\n' "$1" >&2
        cat "$work/lldb.log" >&2
        exit 1
    fi
}
check '^1 location added to breakpoint 1'
check "stop reason = breakpoint 1\.1"
check "frame #0: .*unwind_dep::pass::second at unwind_dep\.rs:$line"
check 'frame #1: .*unwind_dep::pass::first at unwind_dep\.rs:'
check 'unwind_dep::guard::guarded at unwind_dep\.rs:'
check 'unwind_main::main at unwind_main\.rs:'
echo "jit debug and unwind ok"
