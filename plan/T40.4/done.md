# T40.4. Keep downstream units after a public API edit: done

Merged as PR #79 (`67d3eb1`).

The shim encodes codegen units with visible paths off (`with_no_visible_paths!`), so no unit's dependency-graph
task reads `visible_parent_map` any more and a new public item upstream leaves downstream units green.

Checked with the new `zig build test-upstream-api-reuse` (8 of 8 units reused after a new `pub fn` upstream; 0 of 8
before the fix), `mise run ci` on macOS arm64 at `af8a76a` (the PR merged with main `83c9c0c`) and GitHub CI on
ubuntu, macOS and Windows at the same commit. A/B on rust-analyzer (`docs/perf/t40/visible-paths.md`): the API edit
went from 6.75 s to 3.89 s p50 (units reused 262/775 to 774/775); the body edit did not change (2.97 s, 2.96 s).
