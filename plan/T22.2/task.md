---
status: in progress
priority: P2
complexity: 1
readiness: 90%
agent: Claude Code / claude-fable-5-2
---

# T22.2. The shim's tables hash as rustc's do

The encoder in the shim keeps a table for every part of a module (types, layouts, ABIs, symbols, spans, ...) and two caches for the crate. They were `std::collections::HashMap`, whose SipHash was 82 to 102 ms of the second `encode_cgu` takes for tokio's largest test crate (`rt_common`), partly because whole `FnAbi` values are keys. rustc's own `FxHashMap` is already linked into the shim.

Done means: the tables and caches of `shim/src/encode.rs` are `FxHashMap`s, the stream to the code generator is byte for byte what it was, and the cost of hashing is measured before and after.

Check: `zig build test` passes, with a unit test that a table numbers its entries by the order they come in; the streams of every code generator run of a clean tokio test build are byte-identical to main's.

## Execution plan

1. `shim/src/encode.rs`: `FxHashMap` (`rustc_data_structures::fx`) in `CrateCache`, `Table` and `Encoder::instance_abis`. No map is walked, only looked up in, and ids are positions in a `Vec`, so the hasher cannot show in a module.
2. A unit test of `Table`: ids in the order of insertion, an entry reserved before it is filled, `finish` in the same order.
3. Verify: a clean tokio test build with main's shim and with this one, every stream to the code generator captured and compared; the objects of the replayed streams compared; rustc on `rt_common` sampled at 1 ms with both, five runs each.
4. Docs: `docs/BENCH_TOKIO.md`, how to profile the shim and what its hashing costs.

Out of scope: one output buffer for every unit in place of one per unit (`binary::to_vec`). Measured with this task: 9 ms less serializing on `rt_common`, and a peak RSS 3 MB higher, because the largest unit's buffer stays while the later ones are encoded. Not done.
