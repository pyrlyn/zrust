# T29. zjit: scalar locals in registers

Merged in [#61](https://github.com/pyrlyn/zrust/pull/61) (`a19b5fb`). A scalar local that is only read and assigned has a virtual register of its own
(`registerLocals` in `src/codegen/zjit/body.zig`). Test: `tests/run-pass/register_locals.rs` (`zjit: strict`).

11 of the twelve programs run 1.4 to 2.5 times faster ([report](../../docs/perf/2026-12-t29-register-locals.md)). The
differential run of seed 3 refuses the same units as before and has no mismatch.
