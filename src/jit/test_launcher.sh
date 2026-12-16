# Rust's panic symbolizer can read a Mach-O debug map, but cannot enumerate
# anonymous JIT code. Only an explicit backtrace needs an on-disk image.
run_test() {
    runner=$1
    manifest=$2
    shift 2
    case "${RUST_BACKTRACE:-0}" in
        0) exec "$runner" "$manifest" "$@" ;;
    esac
    set -eu
    work=$(mktemp -d "${manifest%/*}/trace.XXXXXXXX")
    trap 'rm -rf "$work"' EXIT
    link_test
    "$work/test" "$@"
}

link_test() {
    set -- -arch arm64 -platform_version macos 11.0 11.0 -dead_strip -no_exported_symbols \
        -syslibroot "$(/usr/bin/xcrun --sdk macosx --show-sdk-path)" -o "$work/test"
    while IFS= read -r line; do
        path=${line#* }
        case "$line" in
            'dylib /System/Library/Frameworks/'*.framework/*) set -- "$@" -framework "${path##*/}" ;;
            'dylib /'*) set -- "$@" -rpath "${path%/*}" "$path" ;;
            'object /'*|'archive /'*) set -- "$@" "$path" ;;
            *) echo 'zrust-jit: invalid test manifest' >&2; exit 1 ;;
        esac
    done <"$manifest"
    /usr/bin/xcrun ld "$@" -lSystem
}
