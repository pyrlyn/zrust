# T22.4. Variant names once for a module in the binary form

Merged in [#38](https://github.com/pyrlyn/zrust/pull/38) (`3493e6f`).

A variant is a number in the binary form, named where a module first uses it (`Numbering` in `src/zrmir/binary.zig`,
`shim/src/binary.rs`; `docs/ZRMIR.md` §1.3). Both sides go by names, so a disagreement between the declarations is an
error. The stream of a clean tokio test build went from 550.1 to 409.9 MB; the code generator peaks 10% lower on the
largest unit; a whole build takes the same time.

Checked then: 1,201 of 1,204 object files are byte-identical to main's, the other three are `autocfg` probes with a
random name in every build; `zrust-codegen --check` passed all 1,034 captured modules. Hosted CI passed on Linux, macOS
and Windows.
