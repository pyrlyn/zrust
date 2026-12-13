---
status: in progress
priority: P0
complexity: 2
readiness: 80%
agent: Anthropic / claude-opus-5-5
---

# T43.3. The u128 of a failed enum construction check

Part of T43. rustc checks the value an enum is made from by `transmute` (`-Z ub-checks`, on in debug builds) and
panics through `panic_invalid_enum_construction(source: u128)`. zjit read the source as one scalar and refused the
unit as "the ZRMIR is inconsistent: a value that is not a scalar where one belongs": 16 units of 9 crates of
rust-analyzer (every `log::max_level`, `SyntaxKind::from`, ...). Done means the panic call passes the `u128` in two
registers, and a strict run-pass test panics with the message stock rustc prints.

Execution plan:

1. `src/codegen/zjit/body.zig`: `lowerAssert` passes both halves of a wide source; `callScalars` takes a `wide`
   argument in two registers (and refuses one that would need a padding register).
2. `tests/run-pass/enum_construction.rs` (`zjit: strict`, `-Z ub-checks=yes` so the `-O` build checks too).

Check: `mise run ci`; the rust-analyzer refusal count of T43.1 loses the "ZRMIR is inconsistent" reason.
