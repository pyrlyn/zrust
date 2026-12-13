---
status: in progress
priority: P0
complexity: 5
readiness: 55%
agent: Anthropic / claude-opus-5-5
---

# T44. A native runner replaces LLVM ORC in zrust-jit

Debug, `cargo run` and `cargo test` builds are to go through zjit only. JIT mode (`zrust-jit`, docs/ZJIT.md "JIT
mode") still loads a program's objects through LLVM ORC, so running a debug build needs libLLVM. The runner is to
load and link Cargo's objects and archives itself, on zjit's executable memory, starting with Mach-O arm64, so that
running a debug build needs no LLVM at all. Release builds are not touched: no ZJIT and no runner on `--release`.

Done means: on a clean macOS arm64 environment without the LLVM library, a debug build runs through the native
runner with LLDB breakpoints and backtraces with files and lines, unwinding across several codegen units with `Drop`,
thread-locals including their destructors at thread exit, and all 190 Tokio test executables passing (the checks of
T41, #76). `zrust-jit` links no LLVM. Anything zjit cannot provide yet is named here as an explicit blocker.

## Execution plan

Each step is a subtask with its own PR, stating the PR it depends on, with `mise run ci` on macOS arm64 and GitHub
CI on its exact commit, and timings to the first working result (the program's output or a passing test).

1. **zjit: an executable image** (pyrlyn/zjit PR). One mapping per program: code (`MAP_JIT`, written inside the
   thread's write window) and data (RW) side by side, so ADRP and 32-bit deltas reach between them. No second code
   generator: the runner only copies and patches bytes.
2. **T44.1: the Mach-O arm64 loader** (`src/jit/macho.zig`, `src/jit/link.zig`, `src/jit/unwind.zig`; unit tests on objects zjit's own `object.Module`
   writes). Reads the manifest's objects and archives (`__.SYMDEF` symbol tables, only the members a symbol needs),
   resolves symbols (strong over weak, then the dynamic libraries through `dlsym`), lays sections out in the image,
   applies the relocations (`UNSIGNED`, `SUBTRACTOR` pairs, `BRANCH26` with stubs for far and dynamic targets,
   `PAGE21`/`PAGEOFF12`, `GOT_LOAD_*`, `POINTER_TO_GOT`, `TLVP_LOAD_*`, `ADDEND`), fixes up `__eh_frame`, builds one
   `__unwind_info` for the whole image from `__compact_unwind` (personalities, LSDAs, DWARF-mode entries) and hands
   it to libunwind (`__unw_add_find_dynamic_unwind_sections`), runs `__mod_init_func`.
3. **Thread-locals**: native Mach-O TLVs (`__thread_vars`, `__thread_data`, `__thread_bss`): one pthread key per
   image, a thunk with `tlv_get_addr`'s register contract, per-thread blocks freed at thread exit after the
   program's own destructors (a pthread key destructor: pthread runs key destructors in creation order, after the
   key dyld's `_tlv_atexit` uses) (`src/jit/tls.zig`). Emulated TLS (`__emutls_get_address`) stays for
   objects built with `-Z tls-model=emulated`. TLVs of `std`'s dylib are reached through their descriptors (`dlsym`).
4. **T44.2: debugging** (`src/jit/debug.zig`, `src/jit/gdb_jit.zig`): the GDB JIT interface without LLVM (`__jit_debug_descriptor`,
   `__jit_debug_register_code`): one in-memory Mach-O per object with its sections at their run addresses, its
   symbols, and its `__DWARF` sections relocated, so LLDB stops at source lines and backtraces with files and lines.
5. **T44.2: wiring**: `zrust-jit` runs the loader instead of ORC, links no libLLVM, and drops `src/jit_unwind.zig`
   (the JITLink workaround of #76). `tests/jit/jit_mode.rs` and `tests/support/jit-debug-unwind.sh` keep passing;
   new tests: thread-local destructors at thread exit, a panic across codegen units with `Drop`.
6. **Checks**: all 190 Tokio test executables in JIT mode (`scripts/bench_tokio.py zrust-jit`), with and without
   debug info; run time per executable against #76's ORC runner; `otool -L zig-out/bin/zrust-jit` shows no LLVM.
   Then `plan/T44/done.md`.

Not in scope: the profile split and the strict flag (T42), zjit coverage (T43), the debug pipeline measurements
(T45), the clean-environment proof (T46).
