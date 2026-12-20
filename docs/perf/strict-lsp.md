---
title: "From a Rust edit to a Vim symbol result"
tags:
  - zrust
  - research
---

# From a Rust edit to a Vim symbol result

Run on Apple Silicon. Keep a clean checkout of rust-analyzer at
`ab4c80c6aaef780c7f046b53bf5ecb54be4715ea` (2026-12-07).
Build the base ZRust revision in a separate checkout with `mise install`
and `mise run build`. The candidate must support `zrust cargo`.

```sh
mise install
mise run build
export CARGO_HOME=/absolute/path/to/private-cargo-home
cargo +nightly-2026-11-24 fetch --locked --target aarch64-apple-darwin --manifest-path "$RA/Cargo.toml"
mise run bench-lsp -- --checkout "$RA" --base "$BASE/zig-out" --prefix "$PWD/zig-out" --out "$NEW_DIR" --rounds 20
```

The command leaves isolated source snapshots, Cargo targets, the native
installations, live compiler diagnostics and `rows.csv` in a new directory.
Allow room for three full builds. It runs the stock pinned nightly,
the base driver with strict dev codegen and the system linker, and
the candidate's strict native Cargo launcher. The base and candidate
installations omit the backend LLVM library. The pinned rustc frontend,
prebuilt standard library and external build tools remain installed.

All times are seconds. Each row starts before the save, runs a locked
offline build with 16 jobs, launches a new Vim with no user configuration
and ends when the client has checked the first document symbol. Vim
starts the new server and verifies its version in the initialize response.
It opens a modified, unsaved Rust buffer in a small Cargo workspace and
checks the name and kind returned by `textDocument/documentSymbol`.
The file on disk defines a different function. Server shutdown is checked
outside the timer. This measures a syntax request, not full workspace
indexing, semantic completion or a production editor plugin.

- `build` includes the edit, Cargo, rustc and linking or launcher creation.
- `init` covers process launch, loading and the initialization handshake.
- `request` includes the open notification, symbol request and validation.
- `total` also includes editor startup and client overhead. Compute
  percentiles directly on this column per mode and scenario.
- `rustc` counts live compiler calls with output requests apart from
  metadata probes. `probes` and `rejected` track those separately.
  `regular` and `reused` count regular CGUs, excluding allocator shims.
  The remaining fields come from live backend audit reports. A fully
  reused crate may skip codegen. Zeros for stock rustc mean no ZRust
  instrumentation, never evidence about the stock LLVM backend.

Each body edit changes the version formatter. The API row adds and calls
an ide-ssr function. The feature row toggles `force-always-assert` with
no source changes. Both results are observable in the version. Revert
restores both original files and the original features. Each mode has
its own copy so no-op and revert checks observe its own history.

[T59: processor slots in a cold build](t59/results.md) measures Cargo's jobs and the code generator's threads on the
cold build of this benchmark, and the time from it to the first answer.
