# T46.2. Verify the editor result

Added the rotating benchmark and Vim client in #97. Verified all three
configurations with a changing server marker and a unique unsaved function.
The [raw samples and timings](../../docs/perf/t46/results.md) include cold,
unchanged, body, public API, feature and rollback runs. The harness regression
tests include retaining the Cargo jobserver descriptors.
