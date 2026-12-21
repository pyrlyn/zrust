---
title: ZRust release and binary installation
tags:
  - zrust
  - guide
---

# ZRust release and binary installation

There are no prebuilt packages until the first distribution release has passed
the native packaging and install checks. Source installs still use the
[repository README](../README.md).

## Publish a release

Run **Actions → Release → Run workflow** on the default branch. Choose
`patch`, `minor`, or `major`. The workflow selects the highest stable
`vMAJOR.MINOR.PATCH` tag (ignoring prerelease and malformed tags); with no
stable tag, it starts from `0.0.0`. Run with **Publish** unchecked first:
it creates Actions artifacts only, not a Git tag or GitHub Release.

The native macOS arm64 and Linux x86-64 jobs build, unpack and run a sample
compiled by both strict ZJIT and the LLVM backend. The workflow checks archive
SHA-256 digests, prepares the Homebrew formula and pinned mise config, and
collects licenses: every library in the archive's `lib/` must match an entry in
`scripts/package-release.py`, whose license text from `release/licenses/` goes
into `THIRD_PARTY_LICENSES/`; a library without one stops packaging. Only GNU
libiconv is LGPL (2.1), and its notice names the exact source archive. zlib,
zstd (BSD-3-Clause), libxml2 (MIT), liblzma (0BSD), ICU and LLVM/libc++ carry
their own permissive licenses. On Linux, GCC's `libgcc_s` and `libstdc++` ship
with GPL-3 and the GCC Runtime Library Exception 3.1. Packaging names every
library without a notice at once. With **Publish** checked, the final job verifies the
default branch and version again, attaches the tested files, and publishes a
GitHub Release with generated notes. The separate Homebrew tap is not modified
by the repository's default Actions token.

## Install a published release

Install the pinned Rust frontend and developer libraries in a Rustup on
`PATH`:

```sh
rustup toolchain install nightly-2026-11-24 --component rust-src --component rustc-dev --component llvm-tools
```

- **mise:** use the release's `zrust.mise.toml` as a project's `mise.toml`,
  or merge its tool entry into an existing config. Then run `mise install`
  and `mise exec -- zrust --version`. It pins the version, archive names
  and SHA-256 digests for both supported platforms.
- **Homebrew:** the release includes `zrust.rb`, with digests for each
  supported platform. Submit or update `Formula/zrust.rb` in the
  [Pyrlyn tap](https://github.com/pyrlyn/homebrew-tap) after the release
  assets exist and install tests pass. Once that formula is in the tap,
  use `brew install pyrlyn/tap/zrust`.
- **Archive:** get the archive for your platform and verify it against
  `SHA256SUMS`. Extract it and keep the sibling `bin/` and `lib/`
  directories together; run `bin/zrust` or put `bin/` on `PATH`.

The native Windows compiler is not distributed.
