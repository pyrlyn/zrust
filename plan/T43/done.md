# T43. Done

Strict debug builds of Tokio's tests and of rust-analyzer go through zjit alone. The work is in T43.1 to T43.10, each
with its own `done.md`.

| Condition | Evidence |
| --- | --- |
| rust-analyzer builds without LLVM | 908 of 908 units on zjit, no refusal, with T43.2 to T43.10 combined (#92). Later cold builds: 240 compiler calls, 6,335 units, zero in every LLVM counter in each of 20 rounds ([T47](../../docs/perf/t47/results.md)) |
| Tokio's test targets build without LLVM and pass | 11,372 units, zero LLVM calls, 1,607 tests in 190 harnesses, no failure ([T46](../../docs/perf/t46/results.md)) |
| The rust-analyzer binary behaves as with stock rustc | `analysis-stats` on a probe project prints the same as a stock build, timings aside (#92); every row of T46 checks an answer of the server |
| Each construct has a run-pass test and, where something is still refused, a negative one | named in the subtasks |

These two large builds were measured on the revisions the documents name and were not repeated for this note. No
construct of the two projects is left as a blocker.
