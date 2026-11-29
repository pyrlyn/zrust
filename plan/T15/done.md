# T15. Done

An unoptimized build through ZRust now takes about as long as stock rustc's on the test programs, and a crate of two thousand lines has its ZRMIR written and checked in 1.4 s instead of 6.2 s. The time had not gone to LLVM: `zig build` installed a debug build of `zrust-codegen`, which spent up to 85% of a codegen unit's time decoding JSON, and the shim ran one process per unit, one after another.

`zig build` installs optimized binaries (`-Doptimize=safe` is the default, the safety checks stay on; `-Doptimize=debug` gives a debug build). `zrust-codegen` takes a list of modules and a list of outputs and compiles them on the standard library's thread pool, each module with its own arena, LLVM context and target machine; LLVM's backends are registered once, before the first module, because its list of targets is global and unguarded. It reports every module it could not compile, in the order the modules were given, and a panic names the module its thread was compiling. The shim hands over every unit of a crate in one call and schedules nothing. ZRMIR is unchanged (version 8); no dependency was added.

The owner asked for this together with a code generator on `pyrlyn/zjit`. That part is on the roadmap, not here: zjit writes no object files and compiles integer IR only, and LLVM was not where the time went. A binary encoding of ZRMIR, which is where the time goes now, is on the roadmap too.

One thing is done in a way the plan did not name: no test compiles two modules in one call on purpose, because every program of `tests/run-pass` already hands over two (the program and the allocator shim). The two new tests cover what those do not: every failed module is named, and modules without an output each are refused.

Pull request: https://github.com/pyrlyn/zrust/pull/19 (commits `aacf061`, `fd759ff`, `477bd4d`, `a5058f1`).

## How it was checked

- `zig build test --summary all` on macOS arm64: 348 of 348 steps. It includes `test-run-pass`, which builds each program in `tests/run-pass/` with stock rustc once and with zrust twice (plain and `-O`), runs them and compares what they print and how they end; every one of those builds goes through the new hand-over.
- Timings, macOS arm64 with 10 cores, best of three runs, unoptimized builds, `main` at `a2fe66d` as `zig build` built it against this branch: the table is in `plan/README.md` ("Build time") and in the pull request. In short: `hello.rs` 0.37 s to 0.30 s (stock rustc 0.29 s); the shim crate's ZRMIR written and checked 6.15 s to 1.44 s; `zrust-codegen --check` of its 16 units 4.96 s to 0.14 s; the three units that compile 1.10 s to 0.17 s; `zig build test` with the binaries built 10.2 s to 8.9 s of wall clock and 41.9 s to 26.7 s of CPU.
- `safe` was compared with `fast` before it was chosen: checking the 16 units one after another takes 0.65 s and 0.57 s.
- The shim crate built through `zrust rustc`: the 13 units that are refused are all named in one run.
- Both CI jobs of the pull request passed on commit `a5058f1`, the last one before this report: `build (macos-latest)` and `build (ubuntu-latest)`. SonarCloud's quality gate passed with no new issues.
- `zig fmt --check build.zig src`.

## Known gaps

Those of the code generator are listed in `plan/README.md` ("Known gaps after the fourth part of A7"). Beyond them:

- The timings were taken on macOS arm64 alone. On Linux x86_64 the change is covered by CI's test run, not by timings.
- Nothing tests that the modules are in fact compiled in parallel, or that the output keeps the order of the modules when they finish out of order; both were seen by hand on the shim crate.
- The panic that names its module has no test: no input is known to make the code generator panic.
- An LLVM built without threads was not available, so the one-at-a-time path was not run.
- The intermediate commits of the pull request were not built one by one; only its final tree was tested.
