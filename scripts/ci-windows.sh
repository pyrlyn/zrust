#!/usr/bin/env bash
# Honest Windows CI subset: pinned tools, plus unit tests that do not need LLVM.
# A full `zig build` is not supported on Windows yet; see toolchain.md.
set -euo pipefail

if [ "$(zig version)" != "0.17.1" ]; then
  echo "expected zig 0.17.1, got: $(zig version)" >&2
  exit 1
fi

active="$(rustup show active-toolchain)"
case "$active" in
  *nightly-2026-11-24*) ;;
  *)
    echo "expected toolchain nightly-2026-11-24, got: ${active}" >&2
    exit 1
    ;;
esac

zig test src/zrmir.zig
zig test src/frontend_cache.zig
zig test src/incremental.zig
zig test src/executable_exports.zig
zig test src/object_cache.zig
