# T22. Compile speed and memory: where the time goes

The report is `docs/perf/2026-12-research.md`, merged in [#32](https://github.com/pyrlyn/zrust/pull/32) (`2bb74c8`). Each candidate taken had a pull request
of its own with measurements, from [#33](https://github.com/pyrlyn/zrust/pull/33) on: T22.1 to T22.12, each with its `done.md`. The report lists the
candidates not taken and what each needs.

One check was not met as written: `zig build test` green on every pull request. [#34](https://github.com/pyrlyn/zrust/pull/34) and [#39](https://github.com/pyrlyn/zrust/pull/39) merged without
hosted builds, and [#41](https://github.com/pyrlyn/zrust/pull/41), [#43](https://github.com/pyrlyn/zrust/pull/43), [#45](https://github.com/pyrlyn/zrust/pull/45), [#46](https://github.com/pyrlyn/zrust/pull/46), [#48](https://github.com/pyrlyn/zrust/pull/48) and [#49](https://github.com/pyrlyn/zrust/pull/49) with a red Linux build, from a broken
documentation link that was not theirs. The builds of main after them passed on Linux, macOS and Windows.
