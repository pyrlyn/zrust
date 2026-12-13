# T44.1 done

In pyrlyn/zrust#80 (commit "T44.1: a Mach-O arm64 linker in memory for the JIT runner"), with pyrlyn/zjit#120 for
`JitImage`. `zig build test-jit-link` passes 12 tests on macOS arm64, among them a program of two zjit-written
objects (calls, a libc stub, GOT and page loads, data pointers, thread-locals in two threads); `mise run ci` passes.
