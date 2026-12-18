# T47.1. Reproducible cold A/B and its breakdown

`mise run bench-cold` times cold starts of the pinned rust-analyzer in alternating order, breaks one build by mode
down into units and compiler passes, times the frontend alone and a definition across files of the real workspace
([how to run it](../../docs/perf/cold-start.md)).

From sources ZRust takes 37.46 s at the median and 42.01 s at the p95 over 20 rounds, the stock nightly 39.60 and
44.81 s. The frontend alone takes 14.10 s from sources and 9.06 s with every third-party unit in place, so neither
scenario gets under 3 s by generating code faster or later ([results and raw rows](../../docs/perf/t47/results.md)).

Checked with the unit tests of the script, the version and symbol checks in every row, and the backend audit: 240
native compilations in every ZRust row and no work by the LLVM backend.
