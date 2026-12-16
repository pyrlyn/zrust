# T53. Pass C structs the way rustc does in strict mode

Difftest seeds 2 to 4 compile in strict mode without a refusal: 1000 of 1000 programs, with the results of stock rustc
(26 were refused after T49, 9 after the first part).

1. **Structs in registers** ([#111](https://github.com/pyrlyn/zrust/pull/111)). A C struct of floats travels in
   floating-point registers, and one of two words may stand beside packed stack arguments. A struct that does not fit
   the registers left goes on the stack whole; it was split between `x7` and the stack, a wrong result in calls between
   zjit's code and LLVM's or Clang's. `zig build test-aggregate-abi` checks both directions against stock rustc,
   `test-darwin-packed-named` against Clang.
2. **Pairs with a float beside vectors** ([pyrlyn/zjit#130](https://github.com/pyrlyn/zjit/pull/130) and its pin here).
   zjit's verifier refused a layout its code generator already had. `zig build test-vector-abi` has two such functions.

A one-off run of 1500 random signatures, each built by stock rustc and by zjit and called from both, gave 1026 that
agree, 474 refused by name and none that differ. `mise run ci` passed on Apple Silicon after each part.
With both parts serde, regex and ripgrep pass their 479, 1413 and 1377 tests in strict mode, every LLVM counter at zero.

Still refused by name: a C struct returned in three or four registers (`struct { float a, b, c; }`), all of the 474.
zjit returns at most two registers, so this needs a change there first; neither the generated programs nor serde,
regex and ripgrep ([T49](../T49/task.md)) need it.
