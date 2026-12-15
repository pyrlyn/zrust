# T46.3. Classify nested Cargo probes

The change in #95 recognizes a standard profile in the enclosing build
directory. The base driver rejected six metadata probes on the pinned
rust-analyzer build. The candidate answered four and rejected none.
Verified nested paths, unknown profiles and a parent traversal in driver
tests and checked the [cold build audit](../../docs/perf/t46/vim.csv).
