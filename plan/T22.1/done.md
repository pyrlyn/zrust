# T22.1. Build zjit's IR directly, without text

Merged in [#33](https://github.com/pyrlyn/zrust/pull/33) (`ff4308c`). `src/codegen/zjit/body.zig` builds the `ir.Func` of a body and hands it to
`Module.addFunc`; no text is written or parsed for a body (`docs/ZJIT.md`).

Checked then: the objects of all 274 code generator runs of a clean tokio test build are byte-identical to main's, and
their CPU time went from 15.97 to 11.64 s. Hosted CI passed on Linux, macOS and Windows.
