# T50. Pass 128-bit integers on the stack in zjit

On Apple's AArch64 zjit now passes a 128-bit integer that does not fit the argument registers on the stack, whole and at
a multiple of 16 bytes, also as a half of a Rust ABI pair, and passes a pair of one and a float. Both sides of a call
take the register left over and the gap before the aligned value as words that mean nothing. `appleStackEnd` in
`src/codegen/zjit/body.zig` repeats zjit's placement of stack arguments, because zjit does not export it.

`tests/support/wide-pair-abi.sh` checks five such signatures against objects of stock rustc, each side calling the
other. It fails when either kind of padding is left out.

Strict refusals of `scripts/difftest.py`, with no wrong result in any configuration:

| Seed | Programs | Before | After |
| --- | ---: | ---: | ---: |
| 2 | 300 | 81 | 49 |
| 3 | 400 | 97 | 63 |
| 4 | 300 | 76 | 46 |

None of those left is for a 128-bit integer: 141 of the 158 programs need vectors that zjit does not pass
([T49](../T49/task.md) for most of them). `mise run ci` passed on Apple Silicon.

Other targets refuse all of this as before, and so does a 128-bit integer after a vector that is on the stack.
