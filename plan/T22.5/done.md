# T22.5. Mangled names once, and no placeholder for a type's name

Merged in [#39](https://github.com/pyrlyn/zrust/pull/39) (`29d1b71`).

A subprogram refers to the symbol that has its name and spells it out otherwise (`LinkageName`), and a build sends no
name for a type: `zrust-codegen` writes the placeholder where a message needs one (`TypeLabel`). The stream went from
409.9 to 339.6 MB, the code generator's peak on the largest unit from 176.0 to 163.5 MB; no time is saved.

Checked then: the same 1,201 of 1,204 object files are byte-identical (the rest are `autocfg` probes), and
`zig build test` passed with the end-to-end tests of `linkage_names.rs`. The pull request was merged without hosted
builds; they passed on Linux, macOS and Windows with main at `688bacc`, which has the change.
