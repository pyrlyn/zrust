---
status: in progress
priority: P2
complexity: 2
readiness: 100%
agent: Claude Code / claude-fable-5-2
---

# T22.12. Remove the object files a crate's earlier compilations left behind

Under `-C incremental` rustc gives the object files of a compilation a suffix of that compilation, so that it never writes over a file the incremental directory also names. Where the object files of a linked crate stay beside it for their debug information (macOS, the default there), every rebuild therefore leaves a new set of names: the units that were compiled again are new files and the old ones stay, and so do the objects of the compilation ZRust made without incremental data before the crate turned out to be large (T22.9). Nothing reads them: the executable names only the objects it was last linked from. The Cargo of the nightly toolchain removes a unit's output directory before every compilation; the stable Cargo does not, and with it T22.11 measured 118 MB of such files in the tokio test build after three rebuilds.

Done means: after a crate is linked, the object files of its earlier compilations are gone from its output directory, with either Cargo, and nothing else is.

Check: for the tokio test build with the stable Cargo, the target directory after rebuilds of all test targets, with and without the change (the variants alternating, median of 3 or more for the times), and the count of object files; rebuild times are not worse; a debugger still stops at a breakpoint by name and shows the source line after a rebuild; `zig build test` has the rule for a file's name and a compilation that removes planted files of both kinds and leaves the others.

## Execution plan

1. `shim/src/stale_objects.rs`: which file names are objects of a compilation of this crate (the two shapes rustc makes: a numbered unit of a compilation without incremental data, and a hashed unit with a compilation's suffix; the helpers unit in both), and the removal of those that the compilation just linked does not own. Unit tests on names and on a directory.
2. `shim/src/backend.rs`, `link`: after `link_binary` has succeeded, if rustc left this compilation's objects in place and `-C save-temps` is not given. Only under Cargo, which gives every unit file names of its own and compiles one unit at a time: outside of it two compilations may share a stem, and then the objects of one are not the leftovers of the other. A file that cannot be removed is a warning.
3. `build.zig`: a compilation as Cargo runs it, with planted files of both kinds, of another crate and of no known shape; a compilation outside of Cargo that leaves them all.
4. Measure on the tokio test build; `docs/perf/`, `docs/ZRMIR.md` §9, `README.md`, `docs/SMALL_TARGET.md`.
