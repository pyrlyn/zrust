---
status: in progress
priority: P0
complexity: 5
readiness: 70%
agent: Claude Code / claude-opus-5-5
---

# T71. Keep the crate hash when an edit only moves lines

Continues [T55](../T55/task.md) on top of #117. There the crate hash of a strict debug library is a hash of its
metadata without the source checksums. Positions in the metadata are counted from the start of the file, so any edit
that adds or removes a line changes the hash of every item below it, and every crate above is compiled again.

Done means: an edit that only moves lines keeps the crate hash, and dependents are restored, unless something they
copy depends on those lines. A dependent built against the old lines must behave exactly as one built from scratch.
Measured on a generated workspace and on rust-analyzer, before and after.

The idea of separate interface digests and spans relative to their item comes from Anthropic's Rattle
(<https://github.com/anthropics/rattle>, Apache-2.0, checked 2026-12-21). Only the idea is taken.

## Execution plan

1. **A digest of what the metadata says, without where.** In `shim/src/interface_digest.rs`, walk every table and
   every crate root field that `rustc_metadata/src/rmeta/encoder.rs` writes, with the same conditions, and hash each
   value with rustc's `StableHash` through a context of our own (`StableHashCtxt`):
   - A span contributes its expansion (hashed without positions) and its parent item, never its position.
   - Values that dependents copy into their own code keep absolute positions, hashed as rustc does, plus the absolute
     place of the item: MIR that the metadata carries (generic, `#[inline]`, `const` items and `const fn`), and macro
     definitions.
   - The order of local definitions is hashed as the encoder assigns their indices.
   - Proc-macro crates keep the hash from #117.
2. **Where positions leak into a dependent.** While hashing a crate's own values, note every span from a file of
   another crate and every expansion of another crate. Write their crates' metadata paths beside the metadata
   (`<stem>.zrleaks`). The reuse record compares those dependencies by all their bytes, not by their crate hash.
   A unit whose stored messages point outside its own sources and the toolchain's is not recorded: replaying them
   would show the old lines of a dependency.
3. **Tests.**
   - Rust: every table and crate root field in the pinned rustc source has a matching hashing call in the shim.
   - `tests/support/reuse.py`: a blank line, a comment and a line added in a private body above public items keep the
     hash and restore dependents; a line added above a generic function, an inline function and a macro does not; a
     glob re-export makes the dependent compare bytes. In Zig: a message that points into a dependency is not
     replayed.
   - The restored dependent's metadata and library are byte for byte those of a fresh compile against the new
     dependency, apart from the random part rustc puts in each invocation's object names.
4. **Measurements.** Alternating A/B rows, #117 against this branch: generated chain and wide workspaces with a body
   edit that adds a line, and the existing rows for regressions. rust-analyzer: a body edit in `hir-ty` that adds a
   line, cold, API edit and no-op, p50 and p95 against stock nightly, once enough disk is free.
5. Draft PR against `t55-cutoff`, results in `docs/perf/t55/relative.md`.
