# T46.4. Run Cargo dev outputs with the native runner

Added the Apple Silicon Cargo entry point in #96. Its dev graph is isolated
by the pinned toolchain, target, native mode, installation paths and file
contents. The real Cargo test starts from an LLVM build and checks fresh
execution, reuse, edits, unsupported input, release and bench. Verified
Tokio and rust-analyzer on the [combined candidate](../../docs/perf/t46/results.md).
